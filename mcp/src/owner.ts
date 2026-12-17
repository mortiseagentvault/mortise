// The self-run path: the agent holds its vault's root (a wallet key and a post-quantum phrase in MORTISE_HOME), and a
// timelock on the vault makes every widening wait while tightening, pausing and sending to the human's wallet run at
// once. These are the owner's tools; MORTISE_OWNER_TOOLS=off leaves them out.
import { closeSync, existsSync, fsyncSync, linkSync, openSync, renameSync, rmSync, writeSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { join } from "node:path";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { encodeFunctionData, toFunctionSignature, formatEther, getAddress, isHex, parseEther, parseEventLogs, type Abi, type AbiFunction, type AbiParameter, type Address, type Hex, type PrivateKeyAccount } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  HssSigner,
  agentLeaseFactoryV2Abi,
  agentLeaseV2Abi,
  automationAbi,
  bellwetherGuardAbi,
  callAdapterFactoryV2Abi,
  callAdapterV2Abi,
  compoundAbi,
  dcaAbi,
  erc20Abi,
  exitTankAbi,
  exitTanksAbi,
  gasTankAbi,
  gasTanksAbi,
  pauseGuardAbi,
  quantumLockV2Abi,
  rebalanceAbi,
  signerAbi,
  subVaultsAbi,
  tank,
  wayBack,
  buildLockV2RootOp,
  decodeMortiseError,
  ecdsaRootSigner,
  encodeRootCall,
  fillTank,
  funds,
  gate,
  gateAbi,
  hssKeyFromPhrase,
  lockSets,
  lockV2Timelock,
  mortise,
  opId,
  pqKeys,
  removeCapCall,
  requestCapCall,
  requestFloorCall,
  requestPlugCalls,
  requestToken,
  requestUnits,
  revokeAdapterCall,
  sendUserOpDirect,
  simulateRootCall,
  singleKeyRoot,
  slhKeyFromPhrase,
  tankPaymaster,
  tankStatus,
  timelockAbi,
  type Call,
  type LockV2Keys,
  type LockV2Root,
  type RootCall,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";
import { inTurn, readPrivateFile, type Connection } from "./config.ts";
import { explain } from "./server.ts";
import { adapterAddress, capSchema, checkPlugs, floorSchema, plugSchema } from "./requests.ts";

export const ownerFiles = (home: string) => ({ root: join(home, "root.key"), phrase: join(home, "quantum.phrase"), hss: join(home, "hss"), schedule: join(home, "schedule.json"), create: join(home, "create.json") });

export interface Owner {
  account: PrivateKeyAccount;
  root: LockV2Root;
  keys: LockV2Keys;
}

/** The root's wallet key and post-quantum keys from MORTISE_HOME. */
export function loadOwner(home: string): Owner {
  const f = ownerFiles(home);
  const k = readPrivateFile(f.root, "root.key");
  const account = privateKeyToAccount((k.startsWith("0x") ? k : `0x${k}`) as Hex);
  const phrase = readPrivateFile(f.phrase, "quantum.phrase");
  const signer = new HssSigner(hssKeyFromPhrase(phrase, 0));
  const slh = slhKeyFromPhrase(phrase, 0);
  const pub = signer.publicKey();
  return {
    account,
    root: { root: singleKeyRoot(account.address), pq: pqKeys({ hss: pub, slh: slh.publicKey }) },
    keys: { hss: { signer, store: fileIndexStore(f.hss, pub.quantumId) }, slh },
  };
}

/** Writes a private file in one step, never over an existing one unless `replace`. */
export function writePrivate(path: string, text: string, replace = false) {
  if (!replace && existsSync(path)) throw new Error(`${path} exists already; it is never replaced`);
  const tmp = `${path}.${randomBytes(8).toString("hex")}.tmp`;
  try {
    const fd = openSync(tmp, "wx", 0o600);
    try {
      writeSync(fd, text);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    // A link fails when the file exists, so two processes can never both write it; a rename replaces.
    if (replace) renameSync(tmp, path);
    else {
      try {
        linkSync(tmp, path);
      } catch (err) {
        // Some file systems have no hard links; creating the file with "wx" also fails when it exists.
        if (!["EPERM", "ENOTSUP", "EOPNOTSUPP"].includes((err as NodeJS.ErrnoException).code ?? "")) throw err;
        const fd = openSync(path, "wx", 0o600);
        try {
          writeSync(fd, text);
          fsyncSync(fd);
        } finally {
          closeSync(fd);
        }
      }
    }
  } finally {
    rmSync(tmp, { force: true });
  }
}

/** Signs and sends a root call from the agent's own key; the tank pays its gas unless `paid` is false. */
export async function runRoot(c: Connection, o: Owner, call: RootCall, paid = true) {
  const op = await buildLockV2RootOp(c.client, c.vault, call, {
    root: o.root.root,
    signers: [ecdsaRootSigner(0, o.account)],
    keys: o.keys,
    ...(paid ? { paymaster: tankPaymaster(c.client, c.vault, { set: lockSets.v2 }) } : {}),
  });
  const res = await sendUserOpDirect(c.client, c.wallet as never, op);
  if (!res.success) throw new Error(`the vault refused the operation: ${res.revertReason ?? "no reason given"}`);
  return res;
}

/** The timelock's refusal of a call, if that is why it fails: "NotScheduled", "NotReady" or "Expired". */
function timelockRefusal(err: unknown): string | undefined {
  const e = err as { name?: string; source?: string; data?: Hex };
  if (e?.name !== "RootCallError" || e.source !== "hook" || !e.data) return undefined;
  return decodeMortiseError(e.data)?.name;
}

/** Undefined when the timelock lets these calls through now, else its refusal; any other failure throws. */
async function refusal(c: Connection, calls: Call[]): Promise<string | undefined> {
  try {
    await simulateRootCall(c.client, c.vault, encodeRootCall({ kind: "execute", calls }));
    return undefined;
  } catch (err) {
    const why = timelockRefusal(err);
    if (!why) throw err;
    return why;
  }
}

/** The chain's time: the timelock counts in it, and the host's clock may differ. */
const chainNow = async (c: Connection) => Number((await c.client.getBlock()).timestamp);

interface Scheduled {
  id: Hex;
  what: string;
  call: { kind: "execute"; calls: { to: Address; value: string; data: Hex }[] };
}
const readSchedule = (home: string): Scheduled[] => {
  const f = ownerFiles(home).schedule;
  return existsSync(f) ? (JSON.parse(readPrivateFile(f, "schedule.json")) as Scheduled[]) : [];
};
const writeSchedule = (home: string, s: Scheduled[]) => writePrivate(ownerFiles(home).schedule, JSON.stringify(s, null, 2) + "\n", true);
const toRoot = (s: Scheduled): RootCall => ({ kind: "execute", calls: s.call.calls.map((x) => ({ to: x.to, value: BigInt(x.value), data: x.data })) });

/** The ready time of `id` from the Scheduled event of a transaction. */
async function scheduledAt(c: Connection, hash: Hex, id: Hex): Promise<number> {
  const receipt = await c.client.getTransactionReceipt({ hash });
  const ev = parseEventLogs({ abi: timelockAbi, eventName: "Scheduled", logs: receipt.logs }).find(
    (l) => l.address.toLowerCase() === mortise.lockV2Timelock.toLowerCase() && l.args.op.toLowerCase() === id.toLowerCase(),
  );
  if (!ev) throw new Error(`the schedule of ${id} is not in transaction ${hash}`);
  return Number(ev.args.readyAt);
}

const saved = (calls: Call[]) => ({ kind: "execute" as const, calls: calls.map((x) => ({ to: x.to, value: (x.value ?? 0n).toString(), data: x.data ?? "0x" })) });

/**
 * Runs owner calls at once when the timelock lets them through (tightening, pausing, sending to the human), and
 * schedules the rest in the same operation: they can run after the delay, and can be cancelled before.
 */
async function change(c: Connection, o: Owner, home: string, calls: Call[], what: string) {
  const whole = await refusal(c, calls);
  if (!whole) {
    const res = await runRoot(c, o, { kind: "execute", calls });
    return { status: "done", transactionHash: res.transactionHash };
  }
  // The timelock judges each call of a batch alone, so each is sorted alone: what it lets through runs now. A call
  // that passes only because it was scheduled alone before stays with the rest: in a batch it would be refused.
  const now: Call[] = [];
  const later: Call[] = [];
  for (const x of calls) {
    const single = opId({ kind: "execute", calls: [x] });
    const scheduledAlone = (await c.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "readyAtOf", args: [c.vault, single] })) !== 0n;
    ((await refusal(c, [x])) || scheduledAlone ? later : now).push(x);
  }
  if (later.length === 0) throw new Error(`the timelock refused the change as a whole (${whole}) but none of its calls alone`);
  const heldCall: RootCall = { kind: "execute", calls: later };
  const id = opId(heldCall);
  const held = later.length === calls.length ? whole : await refusal(c, later);
  if (held !== "NotScheduled" && held !== "Expired") {
    // The widening part is scheduled already (waiting, or ready): only the tightening part runs now.
    const pending = held === "NotReady" ? "is scheduled already and not ready yet" : "is scheduled and ready: run it with mortise_schedule";
    if (!now.length) throw new Error(`this exact change ${pending}`);
    const res = await runRoot(c, o, { kind: "execute", calls: now });
    return { status: "partly done", ranNow: now.length, transactionHash: res.transactionHash, note: `The rest of this change (${id}) ${pending}.` };
  }
  // A single call goes in single mode, which a frozen tank still pays for (its way back).
  const sched = lockV2Timelock.schedule(heldCall);
  const res = await runRoot(c, o, now.length ? { kind: "execute", calls: [...now, sched] } : wayBack(sched));
  // Kept before anything else can fail, so mortise_schedule always knows a change that is on chain.
  writeSchedule(home, [...readSchedule(home).filter((s) => s.id !== id), { id, what, call: saved(later) }]);
  const readyAt = await scheduledAt(c, res.transactionHash, id).catch(() => undefined);
  return {
    status: now.length ? "partly done" : "scheduled",
    ...(now.length ? { ranNow: now.length } : {}),
    scheduledCalls: later.length,
    id,
    ...(readyAt ? { readyAt: new Date(readyAt * 1000).toISOString() } : {}),
    transactionHash: res.transactionHash,
    note: "The timelock makes the widening wait. Run it with mortise_schedule once it is ready; until then it can be cancelled with mortise_schedule, and the human's wallet can pause the vault.",
  };
}

/** The owner's tools, on a vault the agent created on the self-run path. */
/**
 * The contracts a self-run vault's root may call through mortise_root_call: Mortise's own, at their deployed addresses,
 * and per-vault or per-instance ones at an address the agent gives. Lock v2 and the timelock judge every call.
 */
const ROOT_CONTRACTS: Record<string, { abi: Abi; at?: Address; instance?: string }> = {
  gate: { abi: gateAbi as Abi, at: mortise.gate },
  lockV2: { abi: quantumLockV2Abi as Abi, at: mortise.lockV2 },
  timelock: { abi: timelockAbi as Abi, at: mortise.lockV2Timelock },
  signer: { abi: signerAbi as Abi, at: mortise.lockV2Signer },
  gasTanks: { abi: gasTanksAbi as Abi, at: lockSets.v2.gasTanks },
  tank: { abi: gasTankAbi as Abi, instance: "this vault's gas tank (found by itself)" },
  exitTanks: { abi: exitTanksAbi as Abi, at: lockSets.v2.exitTanks },
  exitTank: { abi: exitTankAbi as Abi, instance: "this vault's exit tank" },
  pauseGuard: { abi: pauseGuardAbi as Abi, at: mortise.pauseGuard },
  bellwetherGuard: { abi: bellwetherGuardAbi as Abi, at: mortise.bellwetherGuard },
  subVaults: { abi: subVaultsAbi as Abi, at: mortise.subVaults },
  dca: { abi: dcaAbi as Abi, at: mortise.dca },
  automation: { abi: automationAbi as Abi, at: mortise.automation },
  rebalance: { abi: rebalanceAbi as Abi, at: mortise.rebalance },
  compound: { abi: compoundAbi as Abi, at: mortise.compound },
  leaseFactory: { abi: agentLeaseFactoryV2Abi as Abi, at: mortise.agentLeasesV2 },
  lease: { abi: agentLeaseV2Abi as Abi, instance: "an agent lease" },
  callAdapterFactory: { abi: callAdapterFactoryV2Abi as Abi, at: mortise.callAdaptersV2 },
  callAdapter: { abi: callAdapterV2Abi as Abi, instance: "a call adapter" },
  token: { abi: erc20Abi as Abi, instance: "an ERC-20 token" },
};

/** Lock v2 functions that replace the root's or the post-quantum keys this server signs with. */
const KEY_CHANGES = new Set(["setMembers", "setQuantumKey", "proposeKeys", "executeKeys", "onInstall", "onUninstall", "validateUserOp"]);

/** A JSON value turned into what viem encodes for an ABI parameter: integers as strings or numbers, bytes as hex. */
function abiValue(p: { type: string; components?: readonly AbiParameter[] }, v: unknown, at: string): unknown {
  const list = /^(.*)\[(\d*)\]$/.exec(p.type);
  if (list) {
    if (!Array.isArray(v)) throw new Error(`${at} must be a list`);
    if (list[2] && v.length !== Number(list[2])) throw new Error(`${at} must have ${list[2]} items`);
    return v.map((x, i) => abiValue({ type: list[1]!, components: p.components }, x, `${at}[${i}]`));
  }
  if (p.type === "tuple") {
    const parts = p.components ?? [];
    if (Array.isArray(v)) {
      if (v.length !== parts.length) throw new Error(`${at} must have ${parts.length} fields`);
      return parts.map((q, i) => abiValue(q, v[i], `${at}.${q.name || i}`));
    }
    if (!v || typeof v !== "object") throw new Error(`${at} must be an object or a list`);
    return Object.fromEntries(parts.map((q) => [q.name, abiValue(q, (v as Record<string, unknown>)[q.name ?? ""], `${at}.${q.name}`)]));
  }
  if (/^u?int\d*$/.test(p.type)) {
    const t = typeof v === "number" && Number.isSafeInteger(v) ? String(v) : v;
    if (typeof t !== "string" || !/^-?\d+$/.test(t)) throw new Error(`${at} must be a whole number, as a string for large ones`);
    return BigInt(t);
  }
  if (p.type === "address") {
    if (typeof v !== "string" || !/^0x[0-9a-fA-F]{40}$/.test(v)) throw new Error(`${at} must be an address`);
    return getAddress(v.toLowerCase());
  }
  if (p.type === "bool") {
    if (typeof v !== "boolean") throw new Error(`${at} must be true or false`);
    return v;
  }
  if (p.type === "string") {
    if (typeof v !== "string") throw new Error(`${at} must be text`);
    return v;
  }
  if (/^bytes\d*$/.test(p.type)) {
    if (typeof v !== "string" || !isHex(v) || v.length % 2 !== 0) throw new Error(`${at} must be hex with whole bytes`);
    const n = p.type === "bytes" ? 0 : Number(p.type.slice(5));
    if (n && v.length !== 2 + 2 * n) throw new Error(`${at} must be ${n} bytes`);
    return v;
  }
  throw new Error(`${at} has a type this tool does not take: ${p.type}`);
}

export function addOwnerTools(server: McpServer, c: Connection, home: string, human: Address, hide: (s: string) => string) {
  const o = loadOwner(home);
  const json = (value: unknown) => JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v), 2);
  const ok = (value: unknown) => ({ content: [{ type: "text" as const, text: hide(json(value)) }] });
  const fail = (err: unknown) => ({ content: [{ type: "text" as const, text: hide(explain(err)) }], isError: true });
  // Root operations run one at a time, in the same turn as the work tools' writes: each takes the next one-time
  // post-quantum signature, and all send from the agent's key.
  const run = <T>(fn: () => Promise<T>) => inTurn(c, fn).then(ok, fail);
  const agent = c.agent;

  server.registerTool(
    "mortise_plug",
    {
      title: "Plug adapters in or out",
      description:
        "Owner tool on a self-run vault: gives this agent's work key an adapter with its market, caps and price floors (add), or takes an adapter away (remove). Removing runs at once; adding is a widening, so the timelock schedules it and it can run after the delay with mortise_schedule. When one call does both, the removals run at once and the rest is scheduled. Markets and floors hold for every agent of the vault.",
      inputSchema: {
        add: z.array(plugSchema).max(4).default([]),
        remove: z.array(z.string()).max(8).default([]).describe("Adapter names to take away from this agent"),
      },
    },
    ({ add, remove }) =>
      run(async () => {
        if (add.length + remove.length === 0) throw new Error("name at least one adapter to add or remove");
        const calls: Call[] = [];
        for (const p of add.length ? checkPlugs(c.vault, agent, add as never) : []) calls.push(...(await requestPlugCalls(c.client, agent, p)));
        for (const name of remove) calls.push(revokeAdapterCall(agent, adapterAddress(name)));
        return change(c, o, home, calls, `plug: add ${add.map((p) => p.adapter).join(", ") || "none"}, remove ${remove.join(", ") || "none"}`);
      }),
  );

  server.registerTool(
    "mortise_limits",
    {
      title: "Set caps and floors",
      description:
        "Owner tool on a self-run vault: sets this agent's caps per token and period, removes caps (no spending of that token), sets price floors, and renews this agent's key in the vault until 365 days after the renewal is scheduled. A lower cap in the same period, a removed cap and a higher floor run at once; a higher cap, a new period, a new or lower floor and a renewal are scheduled by the timelock and run after the delay with mortise_schedule. When one call does both, the tightening runs at once and the rest is scheduled. To tighten at once, keep the period and lower the amount.",
      inputSchema: {
        caps: z.array(capSchema).max(8).default([]),
        removeCaps: z.array(z.string().max(42)).max(8).default([]).describe('"ETH" or token addresses whose cap goes to zero'),
        floors: z.array(floorSchema).max(4).default([]),
        renewAgent: z.boolean().default(false).describe("Name this agent's key in the vault until 365 days after the renewal is scheduled; mortise_schedule shows until when it works"),
      },
    },
    ({ caps, removeCaps, floors, renewAgent }) =>
      run(async () => {
        if (caps.length + removeCaps.length + floors.length === 0 && !renewAgent) throw new Error("give at least one cap, cap to remove, floor or renewAgent");
        const calls: Call[] = [];
        for (const cap of caps) calls.push(await requestCapCall(c.client, agent, cap));
        for (const t of removeCaps) calls.push(await removeCapCall(c.client, c.vault, agent, t));
        for (const f of floors) calls.push(await requestFloorCall(c.client, f));
        if (renewAgent) calls.push(gate.setAgent(agent, BigInt((await chainNow(c)) + 365 * 86_400)));
        return change(c, o, home, calls, `limits: ${caps.length} caps, ${removeCaps.length} removed, ${floors.length} floors${renewAgent ? ", agent renewed" : ""}`);
      }),
  );

  server.registerTool(
    "mortise_schedule",
    {
      title: "Scheduled changes",
      description:
        "Owner tool on a self-run vault: lists the changes this server scheduled with their state (waiting; ready; expired when it was not run within the timelock's grace period after it became ready; gone when cancelled or run), and until when this agent's key works in the vault. Runs one that is ready, schedules an expired one again, cancels one, or cancels every change the timelock holds for this vault (cancelAll), including ones this server did not schedule. Cancelling runs at once.",
      inputSchema: {
        action: z.enum(["list", "run", "cancel", "cancelAll"]),
        id: z.string().regex(/^0x[0-9a-fA-F]{64}$/).optional().describe("The change's id from the list, for run and cancel"),
      },
    },
    ({ action, id }) =>
      run(async () => {
        const all = readSchedule(home);
        const [now, grace] = await Promise.all([chainNow(c), c.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "GRACE" }).then(Number)]);
        const state = async (s: Scheduled) => {
          const readyAt = Number(await c.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "readyAtOf", args: [c.vault, s.id] }));
          const st = readyAt === 0 ? "gone" : now < readyAt ? "waiting" : now < readyAt + grace ? "ready" : "expired";
          return { id: s.id, what: s.what, state: st, readyAt: readyAt ? new Date(readyAt * 1000).toISOString() : undefined };
        };
        if (action === "list") {
          const until = Number(await c.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [c.vault, agent] }));
          return { scheduled: await Promise.all(all.map(state)), agentUntil: until ? new Date(until * 1000).toISOString() : undefined };
        }
        if (action === "cancelAll") {
          const res = await runRoot(c, o, wayBack(lockV2Timelock.cancelAll()));
          writeSchedule(home, []);
          return { status: "cancelled all", transactionHash: res.transactionHash };
        }
        const s = all.find((x) => x.id.toLowerCase() === (id ?? "").toLowerCase());
        if (!s) throw new Error("no change with that id was scheduled by this server; list them first");
        const st = await state(s);
        if (action === "cancel") {
          if (st.state !== "gone") await runRoot(c, o, wayBack(lockV2Timelock.cancel(toRoot(s))));
          writeSchedule(home, all.filter((x) => x.id !== s.id));
          return { status: "cancelled", id: s.id };
        }
        if (st.state === "gone") {
          writeSchedule(home, all.filter((x) => x.id !== s.id));
          throw new Error("that change is no longer scheduled: it was cancelled, or it ran");
        }
        if (st.state === "waiting") throw new Error(`that change is ready at ${st.readyAt}`);
        if (st.state === "expired") {
          const again = await runRoot(c, o, wayBack(lockV2Timelock.schedule(toRoot(s))));
          return { status: "scheduled again", id: s.id, readyAt: new Date((await scheduledAt(c, again.transactionHash, s.id)) * 1000).toISOString() };
        }
        const res = await runRoot(c, o, toRoot(s));
        writeSchedule(home, all.filter((x) => x.id !== s.id));
        return { status: "done", id: s.id, transactionHash: res.transactionHash };
      }),
  );

  server.registerTool(
    "mortise_tank",
    {
      title: "Gas tank",
      description:
        "Owner tool on a self-run vault: shows the gas tank that pays for the vault's root operations, fills it with ETH from this agent's own key, sends what it holds to the human's wallet (return, at once; the tank keeps only what this operation may cost), or sets its limits per operation and per day (limits, waits for the timelock). Root operations need the tank: when it runs dry, fill it.",
      inputSchema: {
        action: z.enum(["status", "fill", "return", "limits"]),
        amount: z.string().regex(/^\d+(\.\d{1,18})?$/).optional().describe("ETH, such as 0.005: to add, for fill; to send, for return (all it can by default)"),
        perOp: z.string().regex(/^\d+(\.\d{1,18})?$/).optional().describe("Most ETH one root operation may cost, for limits"),
        daily: z.string().regex(/^\d+(\.\d{1,18})?$/).optional().describe("Most ETH the tank pays in a UTC day, for limits"),
      },
    },
    ({ action, amount, perOp, daily }) =>
      run(async () => {
        if (action === "fill") {
          if (!amount || !(Number(amount) > 0)) throw new Error("give the ETH amount to add, such as 0.005");
          const hash = await fillTank(c.client, c.wallet as never, c.vault, parseEther(amount), lockSets.v2);
          return { status: "filled", transactionHash: hash };
        }
        if (action === "limits") {
          if (!perOp || !daily) throw new Error("give perOp and daily, in ETH");
          return change(c, o, home, [tank.setLimits(parseEther(perOp), parseEther(daily), lockSets.v2)], `tank limits ${perOp} per operation, ${daily} a day`);
        }
        if (action === "return") {
          const t = await tankStatus(c.client, c.vault, lockSets.v2);
          if (!t.exists) throw new Error("this vault has no gas tank");
          // This operation's own cost comes out of the tank first; 5M gas at twice the base fee covers it with room.
          const base = (await c.client.getBlock()).baseFeePerGas ?? (await c.client.getGasPrice());
          const keep = 5_000_000n * base * 2n;
          const most = t.deposit > keep ? t.deposit - keep : 0n;
          const value = amount ? parseEther(amount) : most;
          if (amount && value === 0n) throw new Error("give an amount above zero");
          if (value <= 0n) throw new Error(`the tank holds ${formatEther(t.deposit)} ETH, about what one operation may cost`);
          if (value > most) throw new Error(`the tank can send at most ${formatEther(most)} ETH and still pay for this operation`);
          const res = await runRoot(c, o, wayBack(tank.transfer(t.tank, human, value)));
          return { status: "sent", to: getAddress(human), amountEth: formatEther(value), transactionHash: res.transactionHash };
        }
        const t = await tankStatus(c.client, c.vault, lockSets.v2);
        return t.exists ? { ...t, depositEth: formatEther(t.deposit), leftTodayEth: formatEther(t.leftToday) } : t;
      }),
  );

  server.registerTool(
    "mortise_withdraw",
    {
      title: "Send funds to the human",
      description: `Owner tool on a self-run vault: sends ETH or a token from the vault to the human's wallet ${human}, the one destination the timelock lets funds go to at once.`,
      inputSchema: {
        token: z.string().max(42).describe('"ETH" or the token\'s address'),
        amount: z.string().max(67).describe("In whole units, such as 0.5"),
      },
    },
    ({ token, amount }) =>
      run(async () => {
        const t = await requestToken(c.client, token);
        const value = requestUnits(amount, t);
        if (value <= 0n) throw new Error("give an amount above zero");
        const destination = await c.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "isDestination", args: [c.vault, human] });
        if (!destination) throw new Error(`${human} is not a registered destination of this vault's timelock`);
        const call = t.address === "0x0000000000000000000000000000000000000000" ? funds.sendEth(human, value) : funds.sendToken(t.address, human, value);
        const res = await runRoot(c, o, { kind: "execute", calls: [call] });
        return { status: "sent", to: getAddress(human), transactionHash: res.transactionHash };
      }),
  );

  const contractOf = async (name: string, address?: string) => {
    const k = ROOT_CONTRACTS[name];
    if (!k) throw new Error(`unknown contract ${name}; one of ${Object.keys(ROOT_CONTRACTS).join(", ")}`);
    if (k.at) return { abi: k.abi, address: k.at };
    if (name === "tank") {
      const t = await tankStatus(c.client, c.vault, lockSets.v2);
      if (!t.exists) throw new Error("this vault has no gas tank");
      return { abi: k.abi, address: t.tank };
    }
    if (name === "exitTank") {
      const t = await c.client.readContract({ address: lockSets.v2.exitTanks, abi: exitTanksAbi, functionName: "tankOf", args: [c.vault] });
      if (/^0x0{40}$/.test(t.tank)) throw new Error("this vault has no exit tank");
      return { abi: k.abi, address: getAddress(t.tank) };
    }
    if (!address || !/^0x[0-9a-fA-F]{40}$/.test(address)) throw new Error(`${name} needs the address of ${k.instance}`);
    return { abi: k.abi, address: getAddress(address.toLowerCase()) };
  };
  const pick = (abi: Abi, name: string, signature?: string) => {
    const fns = abi.filter((x): x is AbiFunction => x.type === "function" && x.name === name);
    if (fns.length === 0) throw new Error(`no function ${name} on this contract; call without function to list them`);
    if (signature) {
      const f = fns.find((x) => toFunctionSignature(x) === signature);
      if (!f) throw new Error(`no function ${signature}; the contract has ${fns.map((x) => toFunctionSignature(x)).join(", ")}`);
      return f;
    }
    if (fns.length > 1) throw new Error(`${name} has several forms; give signature, one of ${fns.map((x) => toFunctionSignature(x)).join(", ")}`);
    return fns[0]!;
  };

  server.registerTool(
    "mortise_root_call",
    {
      title: "Any root call",
      description:
        "Owner tool on a self-run vault: reads or calls any function of a Mortise contract as the vault's root, for everything the other owner tools do not name (guardians and recovery, watchers and circuit breakers, Bellwether level, strategy modules, sub-vaults, leases and call adapters for other agents, open markets, pausing, tank and exit tank settings, token approvals). Give contract and function with its arguments; without function it lists the contract's functions. Lock v2 and the timelock judge every call: Gate tightenings, pausing and unlinking, the timelock's own schedule and cancel, sub-vault sweeps, and sending ETH, tokens or positions to the human run at once; every other call is scheduled and runs after the delay with mortise_schedule. The vault's own keys change through the human's recovery, not here. Integers go as strings, addresses and bytes as hex, structs as objects or lists. View functions are read, never sent.",
      inputSchema: {
        calls: z
          .array(
            z.object({
              contract: z.enum(Object.keys(ROOT_CONTRACTS) as [string, ...string[]]),
              address: z.string().regex(/^0x[0-9a-fA-F]{40}$/).optional().describe("For lease, callAdapter and token: which one"),
              function: z.string().max(64).optional(),
              signature: z.string().max(400).optional().describe("The function's full form, such as setCap(address,address,uint128,uint64), when it has several"),
              args: z.array(z.unknown()).max(16).default([]),
            }),
          )
          .min(1)
          .max(8),
      },
    },
    ({ calls }) =>
      run(async () => {
        // A signature alone names its function.
        for (const k of calls) if (!k.function && k.signature) k.function = k.signature.split("(")[0];
        if (calls.length === 1 && !calls[0]!.function) {
          const { abi, address } = await contractOf(calls[0]!.contract, calls[0]!.address);
          const fns = abi.filter((x): x is AbiFunction => x.type === "function");
          return {
            contract: calls[0]!.contract,
            address,
            write: fns.filter((x) => x.stateMutability !== "view" && x.stateMutability !== "pure").map((x) => toFunctionSignature(x)),
            read: fns.filter((x) => x.stateMutability === "view" || x.stateMutability === "pure").map((x) => toFunctionSignature(x)),
          };
        }
        const built: Call[] = [];
        const reads: { call: string; result: unknown }[] = [];
        const picked = await Promise.all(
          calls.map(async (k, i) => {
            if (!k.function) throw new Error(`call ${i} names no function`);
            const { abi, address } = await contractOf(k.contract, k.address);
            const f = pick(abi, k.function, k.signature);
            if (k.contract === "lockV2" && KEY_CHANGES.has(f.name)) {
              throw new Error(`lockV2.${f.name} would change the keys this server signs with; the vault's keys change through the human's recovery`);
            }
            return { k, f, address };
          }),
        );
        const isRead = (f: AbiFunction) => f.stateMutability === "view" || f.stateMutability === "pure";
        if (picked.some((p) => isRead(p.f)) && picked.some((p) => !isRead(p.f))) throw new Error("give reads and writes in separate calls");
        for (const { k, f, address } of picked) {
          if (k.args.length !== f.inputs.length) throw new Error(`${toFunctionSignature(f)} takes ${f.inputs.length} arguments, not ${k.args.length}`);
          const args = f.inputs.map((p, j) => abiValue(p, k.args[j], `${k.contract}.${f.name} argument ${j}${p.name ? ` (${p.name})` : ""}`));
          if (isRead(f)) {
            const result = await c.client.readContract({ address, abi: [f], functionName: f.name, args, account: c.vault } as never);
            reads.push({ call: `${k.contract}.${toFunctionSignature(f)}`, result });
            continue;
          }
          built.push({ to: address, value: 0n, data: encodeFunctionData({ abi: [f], functionName: f.name, args } as never) });
        }
        if (built.length === 0) return { reads };
        return change(c, o, home, built, calls.map((k) => `${k.contract}.${k.function}`).join(", "));
      }),
  );
}
