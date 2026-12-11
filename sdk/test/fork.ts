// Starts anvil on a fork of Robinhood Chain mainnet, so tests run against the live Mortise contracts.
import { spawn, type ChildProcess } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { concat, createPublicClient, createTestClient, createWalletClient, encodeAbiParameters, http, keccak256, parseEther, toBytes, zeroAddress, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { mortise, robinhood } from "@mortiseagentvault/sdk";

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
  // anvil logs every request. Its output goes to a file, never a pipe: a test that blocks this process (spawnSync)
  // stops a pipe from being read, and anvil then stalls on its next log line and answers no request.
  const dir = mkdtempSync(join(tmpdir(), "mortise-anvil-"));
  const logPath = join(dir, "anvil.log");
  const read = () => {
    try {
      return readFileSync(logPath, "utf8");
    } catch {
      return "";
    }
  };
  let anvil: ChildProcess;
  const out = openSync(logPath, "a", 0o600);
  try {
    anvil = spawn(
      "anvil",
      ["--fork-url", forkUrl, "--port", String(port), "--chain-id", "4663", "--hardfork", "osaka", "--accounts", "1", "--retries", "20", "--fork-retry-backoff", "3000", "--compute-units-per-second", "200"],
      { stdio: ["ignore", out, out] },
    );
  } finally {
    closeSync(out);
  }
  try {
    await new Promise<void>((resolve, reject) => {
      const deadline = Date.now() + 60_000;
      const onExit = (code: number | null) => {
        clearInterval(poll);
        reject(new Error(`anvil exited ${code}: ${mask(read())}`));
      };
      const poll = setInterval(() => {
        if (read().includes("Listening on")) {
          clearInterval(poll);
          anvil.off("exit", onExit);
          resolve();
        } else if (Date.now() > deadline) {
          clearInterval(poll);
          anvil.off("exit", onExit);
          anvil.kill("SIGTERM");
          reject(new Error(`anvil did not start: ${mask(read())}`));
        }
      }, 100);
      anvil.once("exit", onExit);
    });
  } finally {
    // anvil keeps writing to the open file; removing its name leaves no copy of the RPC URL behind.
    rmSync(dir, { recursive: true, force: true });
  }
  const transport = http(`http://127.0.0.1:${port}`, { timeout: 120_000 });
  const client = createPublicClient({ chain: robinhood, transport });
  const test = createTestClient({ chain: robinhood, mode: "anvil", transport });
  const accounts = KEYS.map((k) => privateKeyToAccount(k));
  const wallets = accounts.map((account) => createWalletClient({ account, chain: robinhood, transport }));
  for (const a of accounts) await test.setBalance({ address: a.address, value: parseEther("100") });
  return { url: `http://127.0.0.1:${port}`, client, test, accounts, wallets, stop: () => anvil.kill("SIGTERM") };
}

/**
 * Lock v2's second check (lockV2CheckV2), deployed on the fork the way MortiseDeploy does it when the chain does not
 * hold it yet: through the singleton CREATE2 factory, from the forge build in the repository's out/. The address must
 * come out as the SDK's; once it is live on chain this does nothing.
 */
export async function ensureCheckFix(f: Awaited<ReturnType<typeof startFork>>) {
  const live = await f.client.getCode({ address: mortise.lockV2CheckV2 });
  if (live && live !== "0x") return;
  const artifact = JSON.parse(readFileSync(new URL("../../out/MortiseQuantumCheckV2.sol/MortiseQuantumCheckV2.json", import.meta.url), "utf8"));
  const verifier = await f.client.getCode({ address: mortise.slhDsa128s });
  const args = encodeAbiParameters(
    [{ type: "address" }, { type: "address" }, { type: "address" }, { type: "bytes32[]" }],
    [mortise.lockV2, mortise.lockV2Factory, zeroAddress, [keccak256(verifier!)]],
  );
  const hash = await f.wallets[0]!.sendTransaction({
    to: "0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7",
    data: concat([keccak256(toBytes("mortise.v1")), artifact.bytecode.object as Hex, args]),
  });
  if ((await f.client.waitForTransactionReceipt({ hash })).status !== "success") throw new Error("the check fix did not deploy on the fork");
  const code = await f.client.getCode({ address: mortise.lockV2CheckV2 });
  if (!code || code === "0x") throw new Error("the check fix landed at another address than mortise.lockV2CheckV2");
}

/** Hides an RPC key in anything printed. */
export function mask(s: string) {
  return s.replace(/(\/v2\/)[A-Za-z0-9_-]+/g, "$1<key hidden>");
}
