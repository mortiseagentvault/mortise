import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { toFunctionSelector, type Address, type Hex } from "viem";
import {
  ETH,
  actions as sdkActions,
  decodeMortiseError,
  erc20Abi,
  gateAbi,
  actionReceipt,
  callAdapterInfo,
  callAdaptersDeployBlock,
  callAdaptersOf,
  callFunction,
  callStepFor,
  leaseStatus,
  minRate,
  mortise,
  permissions,
  planAction,
  revertData,
  sendActions,
  sendAsQuantumAgent,
  sendSigned,
  sendTrigger,
  simulateActions,
  quantumActReceipt,
  quantumAgentStatus,
  tankStatus,
  vaultStatus,
  x402Collected,
  x402Escrow,
  x402Header,
  x402HeaderFor,
  x402PayerClosed,
  x402PayerDeployBlock,
  x402PayerLimitFor,
  x402PayerPayload,
  x402PayerState,
  x402RefundCall,
  x402Required,
  x402SendPaid,
  x402Settlement,
  x402Terms,
  prepareX402Payer,
  quantumSignal,
  ponsAssets,
  ponsClaimSpecs,
  ponsClaimSteps,
  ponsCredits,
  ponsLaunch,
  ponsSplitRun,
  predictCallAdapter,
  robinhoodUsdg,
  markets,
  type Action,
  type ActionReceipt,
  type GateCall,
  type SendOptions,
  type CallAdapterScan,
  type X402PayerScan,
} from "@mortiseagentvault/sdk";
import { generatePrivateKey } from "viem/accounts";
import { actionSchema, address, callStepOf, toAction, type ActionInput } from "./actions.ts";
import { inTurn, type Connection } from "./config.ts";
import { addCreditTools, gateOf } from "./credit.ts";
import { changeRequest, changeRequestInput } from "./requests.ts";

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
  uniswapV2: mortise.uniswapV2,
  pancakeV3: mortise.pancakeV3,
  pancakeInfinity: mortise.pancakeInfinity,
  aeroSlipstream: mortise.aeroSlipstream,
  oneInch: mortise.oneInchV2,
  listaLending: mortise.listaLending,
  aaveV3: mortise.aaveV3,
  priors: mortise.priors,
  beefy: mortise.beefy,
  pendle: mortise.pendle,
  aeroLiquidity: mortise.aeroLiquidity,
  lighter: mortise.lighter,
  layerZeroOft: mortise.layerZeroOft,
  ccip: mortise.ccip,
  morphoBorrow: mortise.morphoBorrow,
  erc8004: mortise.erc8004,
  x402: mortise.x402,
  x402Payer: mortise.x402Payer,
  credit: mortise.credit,
} as const;
const adapterName = new Map(Object.entries(adapters).map(([name, a]) => [a.toLowerCase(), name]));
const modules = { dca: mortise.dca, automation: mortise.automation, rebalance: mortise.rebalance, compound: mortise.compound } as const;

// MCP hosts give up on a request after about 60 s.
const TOOL_DEADLINE_MS = 45_000;
const WRITE_BUDGET_MS = 45_000;
const SEND_DEADLINE_MS = 30_000;
// A queued write starts only with at least this much of its send time left.
const MIN_SEND_MS = 10_000;
// An x402 price is read before the write starts, inside the same budget.
const QUOTE_DEADLINE_MS = 10_000;
// An x402 payment is not sent again after this, so the answer the host gets is from the last request sent.
const resendUntil = (arrived: number) => arrived + WRITE_BUDGET_MS - 8_000;

const actionList = z.array(actionSchema).min(1).max(16);

/** The MCP server for one agent key in one vault. Every limit is enforced on-chain by the Gate, not here. */
export const SERVER_INFO = { name: "mortise", version: "1.3.0" };

export function createServer(c: Connection, hide: (s: string) => string, o: { selfRun?: boolean } = {}) {
  const server = new McpServer({ ...SERVER_INFO });
  addWorkTools(server, c, hide, o);
  return server;
}

/** The tools of an agent that works in its vault, added to `server`. */
export function addWorkTools(server: McpServer, c: Connection, hide: (s: string) => string, o: { selfRun?: boolean } = {}) {

  // An ECDSA agent sends from its own key, through its lease when it has one. A quantum agent signs with its
  // hash-based key and its relayer sends.
  const sendGate = (call: GateCall, o: SendOptions): Promise<Hex> => {
    if (c.quantum) return sendAsQuantumAgent(c.client, c.wallet, c.agent, c.quantum.key, call, o);
    const via = { ...o, lease: c.lease };
    return call.kind === "execute" ? sendActions(c.client, c.wallet, c.vault, call.actions, via) : sendTrigger(c.client, c.wallet, c.vault, call.module, via);
  };
  const receiptOf = (hash: Hex, timeoutMs: number) => (c.quantum ? quantumActReceipt(c.client, c.agent, hash, timeoutMs) : actionReceipt(c.client, hash, timeoutMs));

  // Call steps are checked against the adapter's own list before anything is signed: the adapter puts the listed
  // function's selector in front of the words, so words meant for another function must never reach it.
  const buildActions = async (inputs: ActionInput[]): Promise<Action[]> => {
    const lists = new Map<string, Awaited<ReturnType<typeof callAdapterInfo>>>();
    for (const a of inputs) {
      if (a.kind !== "call") continue;
      const key = a.adapter.toLowerCase();
      if (!lists.has(key)) lists.set(key, await callAdapterInfo(c.client, a.adapter as Address));
      const info = lists.get(key)!;
      for (const st of a.steps) {
        const fn = info.functions[st.spec];
        if (!fn) throw new Error(`the call adapter ${a.adapter} lists ${info.functions.length} functions; there is no function ${st.spec}`);
        if (st.signature !== undefined) {
          const sel = toFunctionSelector(callFunction(st.signature));
          if (sel !== fn.selector.toLowerCase()) throw new Error(`function ${st.spec} of ${a.adapter} is ${fn.selector}, not ${st.signature} (${sel})`);
        }
        const step = callStepOf(st);
        callStepFor(fn, { args: step.args, value: step.value });
      }
    }
    return inputs.map(toAction);
  };

  // Every output passes through hide, successful ones included: a reason inside a result is still an error text.
  const ok = (value: unknown) => ({ content: [{ type: "text" as const, text: hide(json(value)) }] });
  const fail = (err: unknown) => ({ content: [{ type: "text" as const, text: hide(explain(err)) }], isError: true });
  // Reads have no side effects, so a deadline that leaves them running in the background is harmless.
  const run = <T>(fn: () => Promise<T>) => withDeadline(fn(), TOOL_DEADLINE_MS, "the RPC did not answer in time").then(ok, fail);
  // A write runs within one budget, sending and confirming together, so the host never gives up first. Before
  // the transaction is signed and broadcast, a timeout stops the send itself, so "nothing was sent" is true.
  // Once it is out, the answer is its hash (confirmed, pending or unknown), never an invitation to resend.
  // Writes run one at a time, the owner tools' root operations included, so two of them never pick the same nonce.
  // `then` runs after a confirmed send, within what is left of the budget; its result joins the answer.
  // `info` joins every answer given once the transaction may be out, whatever its fate.
  const act = (
    fn: (o: SendOptions) => Promise<Hex>,
    signal?: AbortSignal,
    then?: (r: ActionReceipt) => Promise<Record<string, unknown>>,
    info: Record<string, unknown> = {},
    // Time counts from arrival, queue included: the host's clock started then.
    arrived = Date.now(),
  ) => {
    return inTurn(c, () => actNow(fn, arrived, signal, then, info));
  };
  // Payments from and refunds of payer keys run one at a time, each to its end even when its tool call gave up, so
  // two of them never check and record the same key at once.
  let payerWork: Promise<unknown> = Promise.resolve();
  // The owner's payee listings read so far, so each payment reads only new blocks.
  const payerScan: X402PayerScan = { scannedTo: x402PayerDeployBlock - 1n, markets: new Set() };
  // The vault's grants of call adapters to this agent, read once and then only the new blocks.
  const callScan: CallAdapterScan = { scannedTo: callAdaptersDeployBlock - 1n, adapters: new Map() };
  const payerTurn = <T>(fn: () => Promise<T>): Promise<T> => {
    const turn = payerWork.then(fn);
    payerWork = turn.catch(() => undefined);
    return turn;
  };
  const actNow = async (fn: (o: SendOptions) => Promise<Hex>, arrived: number, signal?: AbortSignal, then?: (r: ActionReceipt) => Promise<Record<string, unknown>>, info: Record<string, unknown> = {}) => {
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
      return ok({ status: "unknown", transactionHash: signed, note: `sent but the RPC did not confirm it (${explain(err)}); check this hash before sending again`, ...info });
    } finally {
      clearTimeout(timer);
      if (onAbort) signal?.removeEventListener("abort", onAbort);
    }
    let r: ActionReceipt;
    try {
      r = await receiptOf(hash, Math.max(arrived + WRITE_BUDGET_MS - Date.now(), 2_000));
    } catch (err) {
      const name = (err as { name?: unknown } | null)?.name;
      if (name === "TransactionRevertedError" || name === "QuantumActRefusedError") return fail(err);
      return ok({ status: "pending", transactionHash: hash, note: "sent but not confirmed yet; do not send it again, check this hash later", ...info });
    }
    const confirmed = { status: "confirmed", ...r, executed: r.executed.map((e) => ({ ...e, adapter: adapterName.get(e.adapter.toLowerCase()) ?? e.adapter })), ...info };
    if (!then) return ok(confirmed);
    try {
      return ok({ ...confirmed, ...(await withDeadline(then(r), Math.max(arrived + WRITE_BUDGET_MS - Date.now(), 5_000), "the follow-up did not finish in time")) });
    } catch (err) {
      return ok({ ...confirmed, followUp: { error: explain(err) } });
    }
  };

  server.registerTool(
    "mortise_permissions",
    {
      title: "Agent permissions",
      description:
        "What this agent may do in the vault right now: whether it is live and until when (for an agent on a lease, also until when the lease runs), whether the vault is paused, which adapters it may use (call adapters show as name 'call'; mortise_call_adapters lists their functions), and how much of each token is left under its caps in the current window.",
      inputSchema: { tokens: z.array(address).max(20).optional().describe("Tokens to report caps for; native ETH (address zero) is always included") },
      annotations: { readOnlyHint: true },
    },
    ({ tokens }) =>
      run(async () => {
        const list = [ETH, ...(tokens ?? []).filter((t) => t.toLowerCase() !== ETH)] as Address[];
        // Call adapters are made per vault, so the ones this agent may use are found from the vault's own settings.
        const callAdapters = await callAdaptersOf(c.client, c.vault, c.agent, { scan: callScan });
        const isCall = new Set(callAdapters.map((a) => a.toLowerCase()));
        const p = await permissions(c.client, c.vault, c.agent, { adapters: [...Object.values(adapters), ...callAdapters], tokens: list });
        // Through a lease, the agent acts only while both the Gate names the lease and the lease is renewed.
        const lease = c.lease ? await leaseStatus(c.client, c.lease) : undefined;
        return {
          vault: c.vault,
          agent: c.agent,
          live: p.live && (lease ? lease.live : true),
          // An ended lease never runs again, whatever its last renewal said.
          until: lease ? (lease.ended ? 0n : lease.leaseUntil < p.until ? lease.leaseUntil : p.until) : p.until,
          ...(lease ? { leaseUntil: lease.leaseUntil, leaseEnded: lease.ended } : {}),
          paused: p.paused,
          gateInstalled: p.installed,
          openFloor: p.openFloor,
          adapters: p.adapters
            .filter((a) => a.canUse)
            .map((a) => ({ name: adapterName.get(a.adapter.toLowerCase()) ?? (isCall.has(a.adapter.toLowerCase()) ? "call" : undefined), adapter: a.adapter, anyMarket: isCall.has(a.adapter.toLowerCase()) ? false : a.openMarkets })),
          caps: p.caps,
        };
      }),
  );

  server.registerTool(
    "mortise_vault",
    {
      title: "Vault status",
      description:
        "The vault's state: whether the Gate is installed or paused, the timelock delay, the family (parent and number of sub-vaults), its ETH balance, its quantum lock (when it has one) and its gas tank. For a quantum agent, also how many signatures its hash-based key has left.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    () =>
      run(async () => {
        const s = await vaultStatus(c.client, c.vault);
        if (!s.exists) throw new Error(`no vault at ${c.vault}`);
        const t = await tankStatus(c.client, c.vault);
        return {
          vault: s.vault,
          kind: s.kind,
          gate: s.gate,
          timelock: s.timelock,
          family: s.family,
          paymasterOnly: s.paymasterOnly,
          ethBalance: s.ethBalance,
          quantumLock: !s.quantum
            ? undefined
            : s.quantum.version === 2
              ? {
                  version: 2,
                  locked: s.quantum.locked,
                  tainted: s.quantum.tainted,
                  pendingRecovery: s.quantum.pendingRecovery,
                  hss: s.quantum.hss,
                  slhDsa: s.quantum.slhDsa,
                  signaturesLeft: s.quantum.keys.left,
                  pendingKeyChange: s.quantum.pending ? { executableAt: s.quantum.pending.executableAt, expiresAt: s.quantum.pending.expiresAt } : undefined,
                }
              : { version: 1, locked: s.quantum.locked, tainted: s.quantum.tainted, pendingRecovery: s.quantum.pendingRecovery, signaturesLeft: s.quantum.key.left },
          gasTank: t.exists ? { tank: t.tank, deposit: t.deposit, perOpCap: t.perOpCap, leftToday: t.leftToday, frozen: t.frozen } : undefined,
          agent: c.quantum
            ? { kind: "quantum", address: c.agent, signaturesLeft: (await quantumAgentStatus(c.client, c.agent)).left }
            : c.lease
              ? { kind: "lease", address: c.lease, operator: c.wallet.account.address }
              : { kind: "ecdsa", address: c.agent },
        };
      }),
  );

  if (c.lease) {
    const lease = c.lease;
    server.registerTool(
      "mortise_lease",
      {
        title: "Agent lease",
        description:
          "The agent lease this agent acts through: until when the owner has renewed it (leaseUntil), whether it has ended, whether the vault's Gate still names it and until when, and whether the agent can act now. When the owner stops renewing, the lease stops the agent by itself.",
        inputSchema: {},
        annotations: { readOnlyHint: true },
      },
      () =>
        run(async () => {
          const l = await leaseStatus(c.client, lease);
          return {
            lease: l.lease,
            version: l.version,
            vault: l.vault,
            operator: l.operator,
            number: l.number,
            step: l.step,
            maxAhead: l.maxAhead,
            leaseUntil: l.leaseUntil,
            secondsLeft: l.live ? l.leaseUntil - l.now : 0n,
            ended: l.ended,
            live: l.live,
            namedByGate: l.named,
            gateUntil: l.agentUntil,
            paused: l.paused,
            canAct: l.canAct,
          };
        }),
    );
  }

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
        const built = await buildActions(actions);
        const plans = await Promise.all(
          built.map(async (a, i) => {
            try {
              const p = await planAction(c.client, c.vault, a);
              return { index: i, kind: actions[i]!.kind, adapter: adapterName.get(a.adapter.toLowerCase()) ?? a.adapter, market: p.market };
            } catch (err) {
              if (!isRevert(err)) throw err;
              return { index: i, kind: actions[i]!.kind, error: explain(err) };
            }
          }),
        );
        try {
          await (c.lease ? simulateActions(c.client, c.wallet.account.address, c.vault, built, c.lease) : simulateActions(c.client, c.agent, c.vault, built));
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
        "Sends the actions to the Gate as the agent, in one transaction: all of them run or none. They are simulated first, and the Gate refuses anything outside the owner's limits. The agent's key (for a quantum agent, its relayer) pays the gas in ETH. Amounts are integer strings in the token's smallest unit.",
      inputSchema: { actions: actionList },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    async ({ actions }, extra) => {
      const arrived = Date.now();
      let built: Action[];
      try {
        built = await withDeadline(buildActions(actions), QUOTE_DEADLINE_MS, "the RPC did not answer in time");
      } catch (err) {
        return fail(new Error(`${explain(err)}; nothing was sent`));
      }
      return act((o) => sendGate({ kind: "execute", vault: c.vault, actions: built }, o), extra.signal, undefined, {}, arrived);
    },
  );

  server.registerTool(
    "mortise_trigger",
    {
      title: "Trigger a module",
      description: "As the module's keeper, runs what an enabled automation module (dca, automation, rebalance or compound) proposes now. The module refuses when nothing is due. A compound round takes two triggers: collect, then deposit; send the second right after the first.",
      inputSchema: { module: z.enum(["dca", "automation", "rebalance", "compound"]) },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    ({ module }, extra) => act((o) => sendGate({ kind: "trigger", vault: c.vault, module: modules[module] }, o), extra.signal),
  );

  server.registerTool(
    "mortise_call_adapters",
    {
      title: "Call adapters",
      description:
        "The call adapters this agent may use, with every function each one lists: its index, target contract, selector, number of 32-byte argument words, the most ETH per call, the limits on its arguments, whether the vault turned it on, and when it may run next (readyAt, unix seconds, 0 for now). Run one with mortise_execute, action kind 'call', giving the index and the function's signature and values (an entry with selector 0x00000000 is a plain ETH send: give args '0x' and the value). The list of an adapter never changes; the owner turns functions on and off.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    () =>
      run(async () => {
        const now = (await c.client.getBlock()).timestamp;
        const found = await callAdaptersOf(c.client, c.vault, c.agent, { scan: callScan });
        return Promise.all(
          found.map(async (adapter) => {
            const info = await callAdapterInfo(c.client, adapter, c.vault);
            return {
              adapter,
              watchedTokens: [...info.watched, ...(info.vaultTokens ?? [])],
              functions: info.functions.map((f) => ({
                index: f.index,
                target: f.target,
                selector: f.selector,
                words: f.words,
                maxEthPerCall: f.maxValue,
                minIntervalSeconds: f.minInterval,
                rules: f.args.map((r) => ({ word: r.index, check: r.check, value: r.value })),
                enabled: f.enabled,
                readyAt: f.readyAt !== undefined && f.readyAt > now ? f.readyAt : 0n,
              })),
            };
          }),
        );
      }),
  );

  const splitOf = async (launch: Awaited<ReturnType<typeof ponsLaunch>>, adapter: Address, enabled: number[], parts: { to: Address; bps: number }[]) => {
    const r = await ponsSplitRun(c.client, { vault: c.vault, actor: c.agent, adapter, launch, parts, enabled });
    const assets = ponsAssets(launch);
    const steps = r.steps;
    return {
      splitActions:
        r.actions.length === 0
          ? []
          : [
              { kind: "call", adapter, steps: steps.map((s) => ({ spec: s.spec, signature: s.spec === 0 ? "claim()" : "claimToken(address)", values: s.spec === 0 ? [] : [assets[s.spec]] })) },
              ...r.split.flatMap((x) => parts.flatMap((p, i) => (x.amounts[i]! > 0n ? [{ kind: "familyTransfer", token: x.asset, to: p.to, amount: x.amounts[i]!.toString() }] : []))),
            ],
      splitAmounts: r.split.map((x) => ({ asset: x.asset, claimed: x.claimed, split: x.split, parts: parts.map((p, i) => ({ to: p.to, amount: x.amounts[i]! })) })),
    };
  };

  server.registerTool(
    "mortise_creator_fees",
    {
      title: "Pons v3 creator fees",
      description:
        "For a Pons v3 launch: who receives its creator fees, what waits for this vault in the Pons fee escrow per asset (ETH as address zero, the launch token and, for a launch quoted in an ERC-20, the quote token; the escrow keeps one credit per address and asset, across every launch), the claim adapter the owner sets up for the launch, and the call steps that claim every credit above zero. When agentMayUseAdapter is true, steps holds only the claims the vault turned on, ready to run as one mortise_execute action: kind 'call', this adapter, these steps as they are; notEnabled names the assets whose claim the owner has not turned on. When it is false, the owner has not given this agent the adapter and steps cannot run yet. An empty steps list with agentMayUseAdapter true means the vault has no credit to claim. Claims pay the vault only. With split (the keeper's own shares, kept in its settings; the vault's Gate bounds only the destination, this vault's linked sub-vaults, and the cap per asset and period, which this agent's other moves of that asset use too), splitActions is the whole run as mortise_execute actions in order: the claims, then one familyTransfer per sub-vault and asset, each its share of what is claimed, limited to the cap left in the current window and to assets the owner allowed for the family adapter; the rest stays in the vault. splitAmounts gives the numbers. Send splitActions as they are, in one mortise_execute call. splitActions is empty when nothing waits or the agent may not use the claim adapter; the tool fails if the owner has not given this agent the family adapter or a part is not a linked sub-vault.",
      inputSchema: {
        token: address.describe("the launch token on Pons v3"),
        split: z
          .array(z.object({ to: address.describe("a sub-vault of this vault"), bps: z.number().int().min(1).max(10_000).describe("its share in basis points") }))
          .min(1)
          .max(8)
          .optional()
          .describe("the keeper's split: shares add up to 10000"),
      },
      annotations: { readOnlyHint: true },
    },
    ({ token, split }) =>
      run(async () => {
        const launch = await ponsLaunch(c.client, token as Address);
        const assets = ponsAssets(launch);
        const credits = await ponsCredits(c.client, c.vault, assets);
        const adapter = await predictCallAdapter(c.client, ponsClaimSpecs(launch));
        const usable = (await callAdaptersOf(c.client, c.vault, c.agent, { scan: callScan })).some((a) => a.toLowerCase() === adapter.toLowerCase());
        // Credits stay with the vault after the recipient moves on, so the steps follow the credits, not the recipient.
        const all = ponsClaimSteps(launch, credits);
        const enabled = usable ? new Set((await callAdapterInfo(c.client, adapter, c.vault)).functions.filter((f) => f.enabled).map((f) => f.index)) : undefined;
        const steps = enabled ? all.filter((s) => enabled.has(s.spec)) : all;
        return {
          token: launch.token,
          quoteToken: launch.pairToken,
          recipient: launch.recipient,
          recipientIsVault: launch.recipient.toLowerCase() === c.vault.toLowerCase(),
          credits,
          adapter,
          agentMayUseAdapter: usable,
          steps: steps.map((s) => ({ spec: s.spec, signature: s.spec === 0 ? "claim()" : "claimToken(address)", values: s.spec === 0 ? [] : [assets[s.spec]] })),
          notEnabled: enabled ? all.filter((s) => !enabled.has(s.spec)).map((s) => assets[s.spec]) : [],
          ...(split ? (usable ? await splitOf(launch, adapter, [...enabled!], split as { to: Address; bps: number }[]) : { splitActions: [], splitAmounts: [] }) : {}),
        };
      }),
  );

  server.registerTool(
    "mortise_pay_x402",
    {
      title: "Pay an x402 resource",
      description:
        "Pays an x402 resource (HTTP 402) from the vault in USDG on Robinhood Chain: reads the price, funds one payment to the seller the owner listed, and asks again with it. Refuses a price above maxValue (USDG raw units, 1e-6). payer 'escrow' (default) pays through the Mortise escrow, for sellers whose facilitator accepts a contract payer (ERC-1271), as the official x402 facilitator does; every answer after funding carries reclaim.nonce, and if the seller did not collect (payment.collected false), take the payment back with mortise_x402_reclaim after reclaim.validBefore. payer 'key' pays from a one-time key that the vault funds with exactly the price, for sellers that accept only a plain key; the owner must have listed the seller with a limit per payment, and keys are kept in MORTISE_X402_KEY_DIR. Pass payerAddress to pay again from a stored key, for a seller that ties credits or rented machines to the paying key (Texel); the key must hold nothing and its last payment must be collected or past its validBefore. If the seller did not collect (payment.collected false), send the payment back with mortise_x402_refund after refund.validBefore. A seller that charges only once its work is verified names extra.minValidSeconds and collects later: payment.collected false right after paying then means not yet, and the payment stays valid for the seller's maxTimeoutSeconds and past its minValidSeconds, up to a day (other sellers' payments, at most an hour). Do not call again for the same purchase.",
      inputSchema: {
        url: z.string().url().regex(/^https?:\/\//),
        method: z.enum(["GET", "POST"]).default("GET"),
        body: z.string().max(100_000).optional().describe("request body, sent as application/json for POST"),
        maxValue: z.string().regex(/^\d+$/).describe("the most this payment may cost, in USDG raw units (100000 is 0.10 USDG)"),
        payer: z.enum(["escrow", "key"]).default("escrow").describe("escrow (default) or a one-time key"),
        payerAddress: address.optional().describe("with payer 'key': pay again from this stored key, which must hold no USDG"),
      },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    async ({ url, method, body, maxValue, payer, payerAddress }, extra) => {
      const arrived = Date.now();
      const init: RequestInit = method === "POST" ? { method, headers: { "content-type": "application/json" }, body: body ?? "{}" } : { method };
      if (payer === "key" && !c.payerKeys) return fail(new Error("paying with a one-time key needs MORTISE_X402_KEY_DIR, where the keys are kept; nothing was sent"));
      if (payer === "escrow" && payerAddress) return fail(new Error("payerAddress is for payer 'key'; nothing was sent"));
      let quote: { required: ReturnType<typeof x402Required>; r: ReturnType<typeof robinhoodUsdg>; terms: ReturnType<typeof x402Terms>; limit?: bigint };
      try {
        quote = await withDeadline(
          (async () => {
            const first = await fetch(url, init);
            if (first.status !== 402) throw new Error(`expected a 402 answer, got ${first.status}`);
            let json: unknown;
            try {
              json = await first.json();
            } catch {
              json = undefined;
            }
            const required = x402Required(first.headers, json);
            const r = robinhoodUsdg(required);
            const terms = x402Terms(r, (await c.client.getBlock()).timestamp);
            if (terms.value > BigInt(maxValue)) throw new Error(`the price ${terms.value} is above maxValue ${maxValue}; nothing was sent`);
            if (payer === "escrow") {
              const listed = await c.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isMarket", args: [c.vault, mortise.x402, markets.x402Payee(terms.to)] });
              if (!listed) throw new Error(`the seller's payee ${terms.to} is not listed by the vault's owner; nothing was sent`);
              return { required, r, terms };
            }
            // Read here, outside the key's turn: the owner's listings, from the blocks after the last read.
            const limit = await x402PayerLimitFor(c.client, c.vault, terms, payerScan).catch((err) => {
              throw new Error(`${explain(err)}; nothing was sent`);
            });
            return { required, r, terms, limit };
          })(),
          QUOTE_DEADLINE_MS,
          "the seller or the RPC did not answer in time; nothing was sent",
        );
      } catch (err) {
        return fail(err);
      }
      const { required, r, terms } = quote;
      if (payer === "key") {
        const store = c.payerKeys!;
        const limit = quote.limit!;
        let payment: Awaited<ReturnType<typeof prepareX402Payer>> | undefined;
        const refund: Record<string, string> = {};
        return act(
          (o) =>
            payerTurn(async () => {
              const live = () => {
                if (o.shouldSend && !o.shouldSend()) throw new Error("the payment was stopped before it was signed");
              };
              let release: (() => void) | undefined;
              try {
                live();
                const key = payerAddress ? store.load(payerAddress as Address) : generatePrivateKey();
                if (payerAddress) release = store.hold(payerAddress as Address);
                const last = payerAddress ? store.loadLast(payerAddress as Address) : null;
                payment = await prepareX402Payer(c.client, c.vault, terms, key, last, limit);
                live();
                // The record, then a new key, are kept before the vault funds it: without the key an uncollected
                // payment could not come back, and without the record the key could be funded or refunded while this
                // payment is still open.
                store.saveLast(payment.payer, { nonce: payment.nonce, validBefore: payment.validBefore });
                if (!payerAddress) store.save(key);
              } catch (err) {
                release?.();
                throw new Error(`${explain(err)}; nothing was sent`);
              }
              Object.assign(refund, { payer: payment.payer, nonce: payment.nonce, validBefore: payment.validBefore.toString() });
              try {
                return await sendGate({ kind: "execute", vault: c.vault, actions: [sdkActions.x402Payer(payment)] }, o);
              } finally {
                release?.();
              }
            }),
          extra.signal,
          async () => {
            const p = payment!;
            const headers = { ...(init.headers as Record<string, string> | undefined), ...x402HeaderFor(required, r, x402PayerPayload(p)) };
            const paid = await x402SendPaid(url, { ...init, headers }, async () => (await x402PayerState(c.client, p.payer, p.nonce)).used, p.validBefore, { until: resendUntil(arrived) });
            return { payment: { status: paid.response.status, body: paid.body.slice(0, 4000), collected: paid.collected, settlement: x402Settlement(paid.response.headers) } };
          },
          { refund },
          arrived,
        );
      }
      const reclaim = { nonce: terms.nonce, validBefore: terms.validBefore.toString() };
      return act(
        (o) => sendGate({ kind: "execute", vault: c.vault, actions: [sdkActions.x402(terms)] }, o),
        extra.signal,
        async () => {
          const headers = { ...(init.headers as Record<string, string> | undefined), ...x402Header(required, r, terms) };
          const paid = await x402SendPaid(url, { ...init, headers }, () => x402Collected(c.client, terms.nonce), terms.validBefore, { until: resendUntil(arrived) });
          return { payment: { status: paid.response.status, body: paid.body.slice(0, 4000), collected: paid.collected, settlement: x402Settlement(paid.response.headers) } };
        },
        { reclaim },
        arrived,
      );
    },
  );

  server.registerTool(
    "mortise_x402_reclaim",
    {
      title: "Take back an uncollected x402 payment",
      description: "Sends an x402 payment the seller never collected back to the vault, once its validBefore has passed. The agent's key (for a quantum agent, its relayer) pays the gas.",
      inputSchema: { nonce: z.string().regex(/^0x[0-9a-fA-F]{64}$/) },
      annotations: { destructiveHint: false, idempotentHint: true, openWorldHint: true },
    },
    ({ nonce }, extra) =>
      act(async (o) => {
        const call = x402Escrow.reclaim(nonce as Hex);
        await c.client.call({ account: c.wallet.account, to: call.to, data: call.data });
        return sendSigned(c.wallet, call.to, call.data as Hex, o);
      }, extra.signal),
  );

  server.registerTool(
    "mortise_x402_refund",
    {
      title: "Send back a payment held by a one-time payer key",
      description:
        "Sends everything a stored one-time payer key holds back to the vault, with a transfer the key signs: a payment made with payer 'key' that the seller did not collect, once its validBefore has passed, or USDG someone else sent to the key. Refused while the key's last payment can still be collected. The agent's key (for a quantum agent, its relayer) pays the gas.",
      inputSchema: { payer: address.describe("the one-time payer key's address, from mortise_pay_x402's refund.payer") },
      annotations: { destructiveHint: false, idempotentHint: true, openWorldHint: true },
    },
    async ({ payer }, extra) => {
      const arrived = Date.now();
      const store = c.payerKeys;
      if (!store) return fail(new Error("refunds need MORTISE_X402_KEY_DIR, where the payer keys are kept; nothing was sent"));
      // A first look, signing nothing.
      try {
        store.load(payer as Address);
        const last = store.loadLast(payer as Address);
        const { balance } = await withDeadline(x402PayerState(c.client, payer as Address), QUOTE_DEADLINE_MS, "the RPC did not answer in time");
        if (balance === 0n) return ok({ status: "nothing to refund", payer });
        if (!(await withDeadline(x402PayerClosed(c.client, payer as Address, last), QUOTE_DEADLINE_MS, "the RPC did not answer in time"))) {
          throw new Error(`the last authorization of the payer key ${payer} can still be used until ${last.validBefore}: refund it after then`);
        }
      } catch (err) {
        return fail(new Error(`${explain(err)}; nothing was sent`));
      }
      const refunded: Record<string, string> = { payer };
      return act(
        (o) =>
          payerTurn(async () => {
            let release: (() => void) | undefined;
            let call: Awaited<ReturnType<typeof x402RefundCall>>;
            try {
              if (o.shouldSend && !o.shouldSend()) throw new Error("the refund was stopped before it was signed");
              release = store.hold(payer as Address);
              // Checked again in the key's turn: a payment from it may have been funded since.
              call = await x402RefundCall(c.client, c.vault, store.load(payer as Address), store.loadLast(payer as Address));
              if (!call) throw new Error("the key holds nothing now");
              // The refund is an authorization of the key too: recorded before any RPC sees it.
              store.saveLast(call.payer, call.last);
              await c.client.call({ account: c.wallet.account, to: call.to, data: call.data });
            } catch (err) {
              release?.();
              throw new Error(`${explain(err)}; nothing was sent`);
            }
            refunded.value = call.value.toString();
            try {
              return await sendSigned(c.wallet, call.to, call.data, o);
            } finally {
              release?.();
            }
          }),
        extra.signal,
        undefined,
        { refunded },
        arrived,
      );
    },
  );

  server.registerTool(
    "mortise_x402_keys",
    {
      title: "Stored one-time payer keys",
      description:
        "Lists the one-time x402 payer keys kept in MORTISE_X402_KEY_DIR, never the keys themselves: each key's address, the USDG it holds, and whether its last payment can still be collected (until validBefore), and whether a payment or refund holds it now. A key that holds USDG and whose last payment is closed can be refunded with mortise_x402_refund.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    () =>
      run(async () => {
        const store = c.payerKeys;
        if (!store) throw new Error("MORTISE_X402_KEY_DIR is not set");
        return Promise.all(
          store.list().map(async (payer) => {
            let last: ReturnType<typeof store.loadLast> | undefined;
            let note: string | undefined;
            try {
              last = store.loadLast(payer);
            } catch (err) {
              note = explain(err);
            }
            const { balance } = await x402PayerState(c.client, payer);
            const open = last ? !(await x402PayerClosed(c.client, payer, last)) : undefined;
            const busy = store.busy(payer);
            return { payer, balance: balance.toString(), lastPayment: last ? { nonce: last.nonce, validBefore: last.validBefore.toString(), open } : undefined, ...(busy ? { busy } : {}), ...(note ? { note } : {}) };
          }),
        );
      }),
  );

  server.registerTool(
    "mortise_quantum_signal",
    {
      title: "Bellwether quantum signal",
      description:
        "Reads the Mortise Bellwether signal, 0 to 3: how far public discrete-logarithm challenges on curves of the secp256k1 form have fallen (the highest rung in bits) and whether a timed speed test was answered within a day. Also reports how this vault follows it: the level at which any wallet may pause the vault through BellwetherGuard (0 when it does not follow), the signal it was last paused at, and whether a pause can be sent now.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    () => run(() => quantumSignal(c.client, c.vault)),
  );

  if (c.credit) {
    const send = (action: Action, o: SendOptions) => sendGate({ kind: "execute", vault: c.vault, actions: [action] }, o);
    addCreditTools(server, c, c.credit, { ok, fail, explain: (err) => hide(explain(err)), act, send, asks: !c.quantum && !o.selfRun, ...gateOf(c) });
  }

  // Only a key can sign a request: a quantum agent's address is a contract. On a self-run vault the agent holds the
  // root and changes its limits with the owner tools, so it has no owner to ask.
  if (!c.quantum && !o.selfRun) {
    server.registerTool(
      "mortise_request_change",
      {
        title: "Ask the owner for more",
        description:
          "Makes a link for the vault's owner to open in the Mortise app: adapters this agent may use, with their markets, caps and price floors. The app shows the exact changes and the owner signs them with their wallet and post-quantum key; nothing changes until then. Use it when the agent needs an adapter, a market, a higher cap or a floor it does not have. The link is signed with this agent's key and expires after 7 days. Check the result later with mortise_permissions.",
        inputSchema: changeRequestInput,
      },
      (input) =>
        run(async () => {
          const r = await changeRequest(c.wallet.account, c.vault, c.agent, input as never);
          return {
            link: r.link,
            expiresAt: r.expiresAt,
            request: r.request,
            forTheOwner: "Open this link on a computer with the vault's root wallet. Check each change, then sign. If the vault has a timelock, the app schedules the change instead and it runs after the delay.",
          };
        }),
    );
  }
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
