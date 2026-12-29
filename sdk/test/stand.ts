// The credit pool, its server and a played model provider on a local chain, run by private-credit/server's own tests.
import { spawn } from "node:child_process";
import assert from "node:assert/strict";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { createPublicClient, createWalletClient, erc20Abi, http, type Address, type Hex } from "viem";
import { adapterAbi, creditPool, creditPoolAbi, mortise, robinhood, type Action } from "../src/index.ts";
import type { CreditOptions } from "../src/credit/index.ts";

export interface Provider {
  calls: number;
  last: { messages: unknown; stream: boolean; max_tokens: number } | null;
}

/** With `since`, the chain begins that many seconds ago. */
export async function startStand(since = 0) {
  const cwd = process.env.CREDIT_SERVER ?? fileURLToPath(new URL("../../private-credit/server", import.meta.url));
  const stand = spawn("cargo", ["test", "--release", "--test", "stand", "--", "--ignored", "--nocapture"], { cwd, env: { ...process.env, CREDIT_STAND_SINCE: String(since) }, stdio: ["pipe", "pipe", "inherit"] });
  let done: (said: Provider) => void = () => undefined;
  const at = await new Promise<{ server: string; rpc: string; pool: Address; adapter: Address; vault: Address; model: string }>((resolve, reject) => {
    stand.once("exit", (code) => reject(new Error(`the stand ended with ${code}`)));
    createInterface({ input: stand.stdout! }).on("line", (line) => {
      if (line.startsWith("STAND ")) resolve(JSON.parse(line.slice(6)));
      if (line.startsWith("DONE ")) done(JSON.parse(line.slice(5)));
    });
  });
  const chain = { ...robinhood, rpcUrls: { default: { http: [at.rpc] } } };
  const client = createPublicClient({ chain, transport: http() });
  const wallet = createWalletClient({ chain, transport: http(), account: at.vault });
  const token = await client.readContract({ address: at.pool, abi: creditPoolAbi, functionName: "TOKEN" });
  return {
    at,
    client,
    wallet,
    pool: (server = at.server): CreditOptions["pool"] => ({ server, pool: at.pool, vault: at.vault, fromBlock: 0, fee: 0, cap: creditPool.cap, limit: creditPool.limit }),
    /** Has the stand do something, and tells what the provider was asked so far. */
    tell: (what: Record<string, unknown>) =>
      new Promise<Provider>((resolve) => {
        done = resolve;
        stand.stdin!.write(`${JSON.stringify(what)}\n`);
      }),
    /** Sends an action as the vault's Gate does: the calls the adapter plans, from the vault. */
    async send(action: Action): Promise<Hex> {
      assert.equal(action.adapter, mortise.credit);
      const plan = await client.readContract({ address: at.adapter, abi: adapterAbi, functionName: "plan", args: [at.vault, action.data] });
      let last: Hex = "0x";
      for (const call of plan.calls) {
        last = await wallet.sendTransaction({ to: call.target, value: call.value, data: call.callData });
        assert.equal((await client.waitForTransactionReceipt({ hash: last })).status, "success");
      }
      return last;
    },
    balance: () => client.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [at.vault] }),
    /** Long enough for the server to read the chain, which it does five times a second. */
    seen: () => new Promise((r) => setTimeout(r, 1000)),
    stop() {
      stand.removeAllListeners("exit");
      stand.stdin!.end();
    },
  };
}
export type Stand = Awaited<ReturnType<typeof startStand>>;
