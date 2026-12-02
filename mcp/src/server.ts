import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { Address, Hex } from "viem";
import {
  ETH,
  decodeMortiseError,
  erc20Abi,
  actionReceipt,
  minRate,
  mortise,
  permissions,
  planAction,
  revertData,
  sendActions,
  sendTrigger,
  simulateActions,
  vaultStatus,
  type SendOptions,
} from "@mortiseagentvault/sdk";
import { actionSchema, toAction } from "./actions.ts";
import type { Connection } from "./config.ts";

const adapters = {
  uniswapV3: mortise.uniswapV3,
  uniswapV3Liquidity: mortise.uniswapV3Liquidity,
  uniswapV4: mortise.uniswapV4,
  uniswapV4Liquidity: mortise.uniswapV4Liquidity,
  pons: mortise.pons,
  flap: mortise.flap,
  morphoBlue: mortise.morphoBlue,
  erc4626: mortise.erc4626,
  transfer: mortise.transfer,
  weth: mortise.weth,
  across: mortise.across,
  familyTransfer: mortise.familyTransfer,
} as const;
const adapterName = new Map(Object.entries(adapters).map(([name, a]) => [a.toLowerCase(), name]));
const modules = { dca: mortise.dca, automation: mortise.automation, rebalance: mortise.rebalance } as const;

// MCP hosts give up on a request after about 60 s.
const TOOL_DEADLINE_MS = 45_000;
const WRITE_BUDGET_MS = 45_000;
const SEND_DEADLINE_MS = 30_000;
// A queued write starts only with at least this much of its send time left.
const MIN_SEND_MS = 10_000;

const address = z.string().regex(/^0x[0-9a-fA-F]{40}$/);
const actionList = z.array(actionSchema).min(1).max(16);

/** The MCP server for one agent key in one vault. Every limit is enforced on-chain by the Gate, not here. */
export function createServer(c: Connection, hide: (s: string) => string) {
  const server = new McpServer({ name: "mortise", version: "0.1.1" });

  // Every output passes through hide, successful ones included: a reason inside a result is still an error text.
  const ok = (value: unknown) => ({ content: [{ type: "text" as const, text: hide(json(value)) }] });
  const fail = (err: unknown) => ({ content: [{ type: "text" as const, text: hide(explain(err)) }], isError: true });
  // Reads have no side effects, so a deadline that leaves them running in the background is harmless.
  const run = <T>(fn: () => Promise<T>) => withDeadline(fn(), TOOL_DEADLINE_MS, "the RPC did not answer in time").then(ok, fail);
  // A write runs within one budget, sending and confirming together, so the host never gives up first. Before
  // the transaction is signed and broadcast, a timeout stops the send itself, so "nothing was sent" is true.
  // Once it is out, the answer is its hash (confirmed, pending or unknown), never an invitation to resend.
  // Writes run one at a time, so two of them never pick the same nonce.
  let writes: Promise<unknown> = Promise.resolve();
  const act = (fn: (o: SendOptions) => Promise<Hex>, signal?: AbortSignal) => {
    // Time counts from arrival, queue included: the host's clock started then.
    const arrived = Date.now();
    const run = writes.then(() => actNow(fn, arrived, signal));
    writes = run.catch(() => undefined);
    return run;
  };
  const actNow = async (fn: (o: SendOptions) => Promise<Hex>, arrived: number, signal?: AbortSignal) => {
    const sendLeft = arrived + SEND_DEADLINE_MS - Date.now();
    if (sendLeft < MIN_SEND_MS || signal?.aborted) {
      return fail(new Error("too many writes were waiting, so this one was not started; nothing was sent"));
    }
    let signed: Hex | undefined;
    let stopped = false;
    let timer: NodeJS.Timeout | undefined;
    let onAbort: (() => void) | undefined;
    const late = new Promise<never>((_, reject) => {
      // Set here, in the timer or the host's cancel: the send checks it right before signing and broadcasting.
      const stop = (why: string) => {
        if (!signed) stopped = true;
        reject(new Error(signed ? why : `${why}; nothing was sent`));
      };
      timer = setTimeout(() => stop("the RPC did not answer in time"), sendLeft);
      onAbort = () => stop("the request was cancelled");
      signal?.addEventListener("abort", onAbort, { once: true });
    });
    let hash: Hex;
    try {
      hash = await Promise.race([fn({ shouldSend: () => !stopped, onSigned: (h) => (signed = h) }), late]);
    } catch (err) {
      if (!signed) return fail(err);
      return ok({ status: "unknown", transactionHash: signed, note: `sent but the RPC did not confirm it (${explain(err)}); check this hash before sending again` });
    } finally {
      clearTimeout(timer);
      if (onAbort) signal?.removeEventListener("abort", onAbort);
    }
    try {
      const r = await actionReceipt(c.client, hash, Math.max(arrived + WRITE_BUDGET_MS - Date.now(), 2_000));
      return ok({ status: "confirmed", ...r, executed: r.executed.map((e) => ({ ...e, adapter: adapterName.get(e.adapter.toLowerCase()) ?? e.adapter })) });
    } catch (err) {
      if ((err as { name?: unknown } | null)?.name === "TransactionRevertedError") return fail(err);
      return ok({ status: "pending", transactionHash: hash, note: "sent but not confirmed yet; do not send it again, check this hash later" });
    }
  };

  server.registerTool(
    "mortise_permissions",
    {
      title: "Agent permissions",
      description:
        "What this agent may do in the vault right now: whether it is live and until when, whether the vault is paused, which adapters it may use, and how much of each token is left under its caps in the current window.",
      inputSchema: { tokens: z.array(address).max(20).optional().describe("Tokens to report caps for; native ETH (address zero) is always included") },
      annotations: { readOnlyHint: true },
    },
    ({ tokens }) =>
      run(async () => {
        const list = [ETH, ...(tokens ?? []).filter((t) => t.toLowerCase() !== ETH)] as Address[];
        const p = await permissions(c.client, c.vault, c.agent, { adapters: Object.values(adapters), tokens: list });
        return {
          vault: c.vault,
          agent: c.agent,
          live: p.live,
          until: p.until,
          paused: p.paused,
          gateInstalled: p.installed,
          openFloor: p.openFloor,
          adapters: p.adapters.filter((a) => a.canUse).map((a) => ({ name: adapterName.get(a.adapter.toLowerCase()), adapter: a.adapter, anyMarket: a.openMarkets })),
          caps: p.caps,
        };
      }),
  );

  server.registerTool(
    "mortise_vault",
    {
      title: "Vault status",
      description: "The vault's state: whether the Gate is installed or paused, the timelock delay, the family (parent and number of sub-vaults) and its ETH balance.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    () =>
      run(async () => {
        const s = await vaultStatus(c.client, c.vault);
        if (!s.exists) throw new Error(`no vault at ${c.vault}`);
        return { vault: s.vault, gate: s.gate, timelock: s.timelock, family: s.family, paymasterOnly: s.paymasterOnly, ethBalance: s.ethBalance };
      }),
  );

  server.registerTool(
    "mortise_balances",
    {
      title: "Vault balances",
      description: "The vault's balance of native ETH and of each token given, in the token's smallest unit, with its decimals and symbol.",
      inputSchema: { tokens: z.array(address).max(20).default([]) },
      annotations: { readOnlyHint: true },
    },
    ({ tokens }) =>
      run(async () => {
        const eth = { token: ETH, symbol: "ETH", decimals: 18, balance: await c.client.getBalance({ address: c.vault }) };
        const rest = await Promise.all(
          tokens.map(async (t) => {
            const token = t as Address;
            const [balance, decimals, symbol] = await Promise.all([
              c.client.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [c.vault] }),
              c.client.readContract({ address: token, abi: [{ type: "function", name: "decimals", inputs: [], outputs: [{ type: "uint8" }], stateMutability: "view" }], functionName: "decimals" }).catch(() => undefined),
              c.client.readContract({ address: token, abi: [{ type: "function", name: "symbol", inputs: [], outputs: [{ type: "string" }], stateMutability: "view" }], functionName: "symbol" }).catch(() => undefined),
            ]);
            return { token, symbol, decimals, balance };
          }),
        );
        return [eth, ...rest];
      }),
  );

  server.registerTool(
    "mortise_min_rate",
    {
      title: "Price floor",
      description: "The lowest price the owner accepts when the vault sells tokenIn for tokenOut, as raw tokenOut per 1e36 raw tokenIn (0 means no floor). Swaps below it are refused.",
      inputSchema: { tokenIn: address, tokenOut: address },
      annotations: { readOnlyHint: true },
    },
    ({ tokenIn, tokenOut }) => run(async () => ({ tokenIn, tokenOut, rate: await minRate(c.client, c.vault, tokenIn as Address, tokenOut as Address) })),
  );

  server.registerTool(
    "mortise_simulate",
    {
      title: "Simulate actions",
      description:
        "Runs actions exactly as mortise_execute would, without sending anything. Returns the market each action needs, or the reason the Gate or an adapter refuses (for example CapExceeded, MarketNotAllowed, NotAgent). Amounts are integer strings in the token's smallest unit.",
      inputSchema: { actions: actionList },
      annotations: { readOnlyHint: true },
    },
    ({ actions }) =>
      run(async () => {
        const built = actions.map(toAction);
        const plans = await Promise.all(
          built.map(async (a, i) => {
            try {
              const p = await planAction(c.client, c.vault, a);
              return { index: i, kind: actions[i]!.kind, adapter: adapterName.get(a.adapter.toLowerCase()), market: p.market };
            } catch (err) {
              if (!isRevert(err)) throw err;
              return { index: i, kind: actions[i]!.kind, error: explain(err) };
            }
          }),
        );
        try {
          await simulateActions(c.client, c.agent, c.vault, built);
          return { ok: true, actions: plans };
        } catch (err) {
          // Only a refusal by the contracts is an answer; an RPC failure is an error of the tool.
          if (!isRevert(err)) throw err;
          return { ok: false, reason: explain(err), actions: plans };
        }
      }),
  );

  server.registerTool(
    "mortise_execute",
    {
      title: "Execute actions",
      description:
        "Sends the actions to the Gate from the agent's key, in one transaction: all of them run or none. They are simulated first, and the Gate refuses anything outside the owner's limits. The agent's key pays the gas in ETH. Amounts are integer strings in the token's smallest unit.",
      inputSchema: { actions: actionList },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    ({ actions }, extra) => act((o) => sendActions(c.client, c.wallet, c.vault, actions.map(toAction), o), extra.signal),
  );

  server.registerTool(
    "mortise_trigger",
    {
      title: "Trigger a module",
      description: "As the module's keeper, runs what an enabled automation module (dca, automation or rebalance) proposes now. The module refuses when nothing is due.",
      inputSchema: { module: z.enum(["dca", "automation", "rebalance"]) },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    ({ module }, extra) => act((o) => sendTrigger(c.client, c.wallet, c.vault, modules[module], o), extra.signal),
  );

  return server;
}

/** A short reason: the contract error by name when it is one, otherwise the error's own short message. */
export function explain(err: unknown): string {
  const data = revertData(err);
  const d = data ? decodeMortiseError(data) : undefined;
  if (d) return d.args.length ? `${d.name}(${d.args.map(String).join(", ")})` : d.name;
  // viem errors carry a one-line shortMessage; checked by shape, as the error may come from another viem copy.
  const short = (err as { shortMessage?: unknown } | null)?.shortMessage;
  if (typeof short === "string") return short;
  return err instanceof Error ? err.message : String(err);
}

/**
 * True when a contract reverted, as opposed to the RPC failing: revert data, error code 3, or the node's
 * "execution reverted". viem also labels a bare internal RPC error as a revert, so its class alone is not enough.
 */
function isRevert(err: unknown): boolean {
  if (revertData(err)) return true;
  for (let e: unknown = err, depth = 0; e && typeof e === "object" && depth < 20; depth++) {
    if ((e as { code?: unknown }).code === 3) return true;
    for (const k of ["details", "shortMessage", "message"] as const) {
      const m = (e as Record<string, unknown>)[k];
      if (typeof m === "string" && /execution reverted/i.test(m)) return true;
    }
    e = (e as { cause?: unknown }).cause;
  }
  return false;
}

function json(value: unknown): string {
  return JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v), 2);
}

function withDeadline<T>(p: Promise<T>, ms: number, message: string): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  const late = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(message)), ms);
  });
  return Promise.race([p, late]).finally(() => clearTimeout(timer));
}
