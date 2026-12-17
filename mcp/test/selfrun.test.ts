// Fork proof of the self-run path of MCP 1.0.0, with the live Mortise contracts: the MCP server, run over stdio as an
// MCP host runs it, makes the agent's key, shows a plan, then creates a Lock v2 vault whose root it holds, with the
// human's wallet as guardian, pause watcher and only destination, and the timelock on last. Its owner tools then
// tighten at once and schedule widenings that run only after the delay (a change that does both is split), schedule an
// expired change again, renew the agent's key, send funds to the human at once, cancel a schedule, fill the tank, make
// any root call (listed, read, tightening at once, widening scheduled), cancel every schedule, and empty the tank to
// the human. No key or phrase appears in any tool output. A restart from MORTISE_HOME alone keeps
// the owner tools, and MORTISE_OWNER_TOOLS=off leaves them out. Run with FORK_RPC set; build first.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { encodeFunctionData, formatEther, getAddress, parseEther, type Address, type Hex } from "viem";
import { ETH, actions, decodeMortiseError, gateAbi, mortise, pauseGuardAbi, quantumLockV2Abi, safe7579Abi, timelockAbi } from "@mortiseagentvault/sdk";
import { startFork } from "../../sdk/test/fork.ts";

const MAIN = fileURLToPath(new URL("../dist/main.js", import.meta.url));
const DAY = 86_400n;
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
let f: Awaited<ReturnType<typeof startFork>>;
let scratch: string;
let home: string;
let client: Client;
let agent: Address;
let vault: Address;
const outputs: string[] = [];

before(async () => {
  f = await startFork();
  scratch = mkdtempSync(join(tmpdir(), "mcp-selfrun-"));
  home = join(scratch, "home");
});
after(async () => {
  await client?.close().catch(() => undefined);
  f?.stop();
  rmSync(scratch, { recursive: true, force: true });
});

const human = () => f.accounts[5]!.address;
const env = (extra: Record<string, string> = {}) => ({ PATH: process.env.PATH ?? "", MORTISE_RPC_URL: f.url, MORTISE_HOME: home, ...extra });
async function start(extra: Record<string, string> = {}) {
  const transport = new StdioClientTransport({ command: process.execPath, args: [MAIN], env: env(extra), stderr: "pipe" });
  const c = new Client({ name: "selfrun-test", version: "0" });
  await c.connect(transport);
  return c;
}
async function call(name: string, args: Record<string, unknown> = {}, c = client) {
  const r = (await c.callTool({ name, arguments: args }, undefined, { timeout: 300_000 })) as { content: { text: string }[]; isError?: boolean };
  const text = r.content.map((x) => x.text).join("");
  outputs.push(text);
  return { isError: r.isError === true, text, value: r.isError ? undefined : JSON.parse(text) };
}
const names = async (c = client) => (await c.listTools()).tools.map((t) => t.name);
const now = async () => (await f.client.getBlock()).timestamp;
async function advance(seconds: bigint) {
  await f.test.increaseTime({ seconds: Number(seconds) });
  await f.test.mine({ blocks: 1 });
}
// The tank pays only within the UTC day its data names, never in the day's last minutes.
async function clearOfMidnight() {
  await f.test.mine({ blocks: 1 });
  if (DAY - ((await now()) % DAY) < 1_800n) await advance(2_000n);
}
const capOf = async () => (await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "cap", args: [vault, agent, ETH] })).limit;

// When the agent's work fails, the call tree of the same Gate call shows which call refused it and why.
interface Frame { type: string; from: string; to: string; input: Hex; value?: Hex; output?: Hex; error?: string; revertReason?: string; calls?: Frame[] }
async function traceGateCall(from: Address, data: Hex) {
  const top = (await f.client.request({ method: "debug_traceCall", params: [{ from, to: mortise.gate, data }, "latest", { tracer: "callTracer" }] } as never)) as Frame;
  const lines: string[] = [];
  const walk = (c: Frame, d: number) => {
    const why = c.output && c.output.length >= 10 ? (decodeMortiseError(c.output)?.name ?? c.output.slice(0, 138)) : "";
    lines.push(`${"  ".repeat(d)}${c.type} ${c.from} -> ${c.to} ${c.input.slice(0, 10)} value=${BigInt(c.value ?? "0x0")}${c.error ? ` ERROR ${c.error} ${c.revertReason ?? ""} ${why}` : ""}`);
    for (const k of c.calls ?? []) walk(k, d + 1);
  };
  walk(top, 0);
  return lines.join("\n");
}

const WETH_PLUG = { adapter: "weth", caps: [{ token: "ETH", amount: "0.01", days: 1 }] };

test("the agent shows a plan, then creates its own vault with the human as guardian, watcher and destination", async () => {
  client = await start();
  assert.ok((await names()).includes("mortise_create_vault"));
  const k = await call("mortise_setup_keys");
  assert.equal(k.isError, false, k.text);
  agent = getAddress(k.value.agent);
  await f.test.setBalance({ address: agent, value: parseEther("1") });

  const refused = await call("mortise_create_vault", { human: human(), timelockDays: 14, recoveryDays: 14 });
  assert.equal(refused.isError, true);
  assert.match(refused.text, /recoveryDays must be shorter/);
  const contract = await call("mortise_create_vault", { human: mortise.gate });
  assert.equal(contract.isError, true);
  assert.match(contract.text, /must be a wallet/);

  const plan = await call("mortise_create_vault", { human: human(), plugs: [WETH_PLUG], bellwether: 2 });
  assert.equal(plan.isError, false, plan.text);
  assert.equal(plan.value.plan.agent, agent);
  assert.equal(await f.client.getCode({ address: plan.value.plan.vault }), undefined, "nothing is created without confirm");

  await clearOfMidnight();
  const made = await call("mortise_create_vault", { human: human(), plugs: [WETH_PLUG], bellwether: 2, confirm: true });
  assert.equal(made.isError, false, made.text);
  vault = getAddress(made.value.vault);
  assert.equal(vault, plan.value.plan.vault);
  const root = getAddress(made.value.root);
  for (const file of ["agent.key", "root.key", "quantum.phrase", "home.json"]) assert.equal(statSync(join(home, file)).mode & 0o777, 0o600, file);

  assert.equal((await f.client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" })).toLowerCase(), mortise.lockV2Timelock.toLowerCase());
  assert.equal(BigInt(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "delayOf", args: [vault] })), 14n * DAY);
  assert.equal(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "isDestination", args: [vault, human()] }), true);
  const [guardians, threshold, delay] = await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "guardiansOf", args: [vault] });
  assert.deepEqual(guardians.map(getAddress), [human()]);
  assert.equal(threshold, 1n);
  assert.equal(delay, 7n * DAY);
  assert.equal(await f.client.readContract({ address: mortise.pauseGuard, abi: pauseGuardAbi, functionName: "isWatcher", args: [vault, human()] }), true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isAgent", args: [vault, agent] }), true);
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isPaymasterOnly", args: [vault] }), true);
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isTainted", args: [vault] }), false);
  assert.equal(await capOf(), parseEther("0.01"));
  assert.notEqual(root, agent, "the root key is not the agent's work key");

  const tools = await names();
  for (const t of ["mortise_execute", "mortise_limits", "mortise_plug", "mortise_schedule", "mortise_tank", "mortise_withdraw", "mortise_root_call"]) assert.ok(tools.includes(t), t);
  assert.ok(!tools.includes("mortise_create_vault") && !tools.includes("mortise_setup_keys"));
  assert.ok(!tools.includes("mortise_request_change"), "an agent that holds the root has no owner to ask");
});

test("the agent works within its cap; tightening runs at once and a widening waits for the timelock", async () => {
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.1") }) });
  const wrap = await call("mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: parseEther("0.004").toString() }] });
  if (wrap.isError) {
    const data = encodeFunctionData({ abi: gateAbi, functionName: "execute", args: [vault, [actions.weth({ wrap: true, amount: parseEther("0.004") })]] });
    const facts = {
      hook: await f.client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" }),
      paused: await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isPaused", args: [vault] }),
      isAgent: await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isAgent", args: [vault, agent] }),
      canUseWeth: await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, agent, mortise.weth] }),
      vaultEth: formatEther(await f.client.getBalance({ address: vault })),
    };
    console.log(`DIAG facts ${JSON.stringify(facts)}\nDIAG call tree of the agent's wrap:\n${await traceGateCall(agent, data)}`);
  }
  assert.equal(wrap.isError, false, wrap.text);

  await clearOfMidnight();
  const lower = await call("mortise_limits", { caps: [{ token: "ETH", amount: "0.008", days: 1 }] });
  assert.equal(lower.isError, false, lower.text);
  assert.equal(lower.value.status, "done", "a lower cap in the same period runs at once");
  assert.equal(await capOf(), parseEther("0.008"));

  await clearOfMidnight();
  const raise = await call("mortise_limits", { caps: [{ token: "ETH", amount: "0.05", days: 1 }] });
  assert.equal(raise.isError, false, raise.text);
  assert.equal(raise.value.status, "scheduled");
  assert.equal(await capOf(), parseEther("0.008"), "nothing changed yet");
  const id = raise.value.id;
  const list = await call("mortise_schedule", { action: "list" });
  assert.equal(list.value.scheduled[0].state, "waiting");
  const early = await call("mortise_schedule", { action: "run", id });
  assert.equal(early.isError, true);
  assert.match(early.text, /ready at/);

  await advance(14n * DAY + 60n);
  await clearOfMidnight();
  const ran = await call("mortise_schedule", { action: "run", id });
  assert.equal(ran.isError, false, ran.text);
  assert.equal(await capOf(), parseEther("0.05"));
});

test("a change that tightens and widens runs the tightening at once and schedules the rest; an expired schedule is scheduled again", async () => {
  await clearOfMidnight();
  // A lower cap in the same period, whatever the cap is now, so this test does not lean on the one before.
  const lowered = ((await capOf()) * 4n) / 5n;
  const mixed = await call("mortise_limits", { caps: [{ token: "ETH", amount: formatEther(lowered), days: 1 }], floors: [{ sell: "ETH", buy: USDG, price: "1000" }], renewAgent: true });
  assert.equal(mixed.isError, false, mixed.text);
  assert.equal(mixed.value.status, "partly done");
  assert.equal(mixed.value.ranNow, 1);
  assert.equal(mixed.value.scheduledCalls, 2);
  assert.equal(await capOf(), lowered, "the lower cap ran at once");
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "minRate", args: [vault, ETH, USDG] }), 0n, "the new floor waits");
  const list = await call("mortise_schedule", { action: "list" });
  assert.ok(list.value.agentUntil, "the list shows until when the agent's key works");
  const until = await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, agent] });

  await advance(28n * DAY + 120n);
  await clearOfMidnight();
  const late = await call("mortise_schedule", { action: "list" });
  assert.equal(late.value.scheduled.find((x: { id: string }) => x.id === mixed.value.id).state, "expired");
  const again = await call("mortise_schedule", { action: "run", id: mixed.value.id });
  assert.equal(again.isError, false, again.text);
  assert.equal(again.value.status, "scheduled again");
  await advance(14n * DAY + 60n);
  await clearOfMidnight();
  const ran = await call("mortise_schedule", { action: "run", id: mixed.value.id });
  assert.equal(ran.isError, false, ran.text);
  assert.ok((await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "minRate", args: [vault, ETH, USDG] })) > 0n);
  assert.ok((await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, agent] })) > until, "the renewal moved the date");
});

test("removing an adapter runs at once; adding it back is scheduled and can be cancelled", async () => {
  await clearOfMidnight();
  const off = await call("mortise_plug", { remove: ["weth"] });
  assert.equal(off.isError, false, off.text);
  assert.equal(off.value.status, "done");
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, agent, mortise.weth] }), false);

  await clearOfMidnight();
  const on = await call("mortise_plug", { add: [{ adapter: "weth", caps: [] }] });
  assert.equal(on.isError, false, on.text);
  assert.equal(on.value.status, "scheduled");
  await clearOfMidnight();
  const cancel = await call("mortise_schedule", { action: "cancel", id: on.value.id });
  assert.equal(cancel.isError, false, cancel.text);
  assert.equal(BigInt(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "readyAtOf", args: [vault, on.value.id] })), 0n);
});

test("funds go to the human at once, and the tank shows and fills", async () => {
  const before = await f.client.getBalance({ address: human() });
  await clearOfMidnight();
  const w = await call("mortise_withdraw", { token: "ETH", amount: "0.01" });
  assert.equal(w.isError, false, w.text);
  assert.equal((await f.client.getBalance({ address: human() })) - before, parseEther("0.01"));

  const t = await call("mortise_tank", { action: "status" });
  assert.equal(t.isError, false, t.text);
  assert.equal(t.value.exists, true);
  const fill = await call("mortise_tank", { action: "fill", amount: "0.002" });
  assert.equal(fill.isError, false, fill.text);
  const t2 = await call("mortise_tank", { action: "status" });
  assert.equal(BigInt(t2.value.deposit) - BigInt(t.value.deposit), parseEther("0.002"));
});

test("any root call: listed, read, a tightening at once and a widening scheduled, then every schedule cancelled", async () => {
  const list = await call("mortise_root_call", { calls: [{ contract: "gate" }] });
  assert.equal(list.isError, false, list.text);
  assert.ok(list.value.write.includes("setAgent(address,uint64)") && list.value.read.includes("isAgent(address,address)"));
  const read = await call("mortise_root_call", { calls: [{ contract: "gate", function: "isAgent", args: [vault, agent] }] });
  assert.equal(read.value.reads[0].result, true);
  const wrong = await call("mortise_root_call", { calls: [{ contract: "gate", function: "setAgent", args: [agent] }] });
  assert.equal(wrong.isError, true);
  assert.match(wrong.text, /takes 2 arguments/);
  const keys = await call("mortise_root_call", { calls: [{ contract: "lockV2", function: "setQuantumKey", args: ["0x" + "00".repeat(16), "0x" + "00".repeat(32)] }] });
  assert.equal(keys.isError, true);
  assert.match(keys.text, /human's recovery/);

  const until = await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, agent] });
  await clearOfMidnight();
  const shorter = await call("mortise_root_call", { calls: [{ contract: "gate", function: "setAgent", args: [agent, String(until - DAY)] }] });
  assert.equal(shorter.isError, false, shorter.text);
  assert.equal(shorter.value.status, "done", "a shorter term for the agent runs at once");
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, agent] }), until - DAY);

  const watcher = f.accounts[6]!.address;
  await clearOfMidnight();
  const widen = await call("mortise_root_call", { calls: [{ contract: "pauseGuard", function: "setWatcher", args: [watcher, true] }] });
  assert.equal(widen.isError, false, widen.text);
  assert.equal(widen.value.status, "scheduled");
  assert.equal(await f.client.readContract({ address: mortise.pauseGuard, abi: pauseGuardAbi, functionName: "isWatcher", args: [vault, watcher] }), false);
  await clearOfMidnight();
  const all = await call("mortise_schedule", { action: "cancelAll" });
  assert.equal(all.isError, false, all.text);
  assert.equal(BigInt(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "readyAtOf", args: [vault, widen.value.id] })), 0n);
  assert.deepEqual((await call("mortise_schedule", { action: "list" })).value.scheduled, []);
});

test("the gas tank's limits wait for the timelock, and the tank sends what it holds to the human at once", async () => {
  await clearOfMidnight();
  const limits = await call("mortise_tank", { action: "limits", perOp: "0.01", daily: "0.05" });
  assert.equal(limits.isError, false, limits.text);
  assert.equal(limits.value.status, "scheduled");
  await clearOfMidnight();
  assert.equal((await call("mortise_schedule", { action: "cancel", id: limits.value.id })).isError, false);

  const before = await f.client.getBalance({ address: human() });
  const t = await call("mortise_tank", { action: "status" });
  await clearOfMidnight();
  const back = await call("mortise_tank", { action: "return" });
  assert.equal(back.isError, false, back.text);
  const sent = parseEther(back.value.amountEth);
  assert.ok(sent > 0n);
  assert.equal((await f.client.getBalance({ address: human() })) - before, sent);
  const after = await call("mortise_tank", { action: "status" });
  assert.ok(BigInt(after.value.deposit) + sent < BigInt(t.value.deposit), "the rest paid for the operation");
  const tooMuch = await call("mortise_tank", { action: "return", amount: "1" });
  assert.equal(tooMuch.isError, true);
  await client.close();
});

test("a restart keeps the owner tools, MORTISE_OWNER_TOOLS=off leaves them out, and no tool output held a key", async () => {
  const again = await start();
  try {
    const tools = await names(again);
    assert.ok(tools.includes("mortise_limits") && tools.includes("mortise_execute") && tools.includes("mortise_root_call"), tools.join(","));
    assert.ok(!tools.includes("mortise_request_change"), tools.join(","));
    const v = await call("mortise_vault", {}, again);
    assert.equal(getAddress(v.value.vault), vault);
  } finally {
    await again.close();
  }
  const off = await start({ MORTISE_OWNER_TOOLS: "off" });
  try {
    const tools = await names(off);
    assert.ok(tools.includes("mortise_execute"));
    assert.ok(!tools.some((t) => ["mortise_limits", "mortise_plug", "mortise_schedule", "mortise_tank", "mortise_withdraw", "mortise_root_call", "mortise_request_change"].includes(t)), tools.join(","));
  } finally {
    await off.close();
  }
  const secrets = ["agent.key", "root.key"].map((x) => readFileSync(join(home, x), "utf8").trim().replace(/^0x/, "").toLowerCase());
  const phraseWords = readFileSync(join(home, "quantum.phrase"), "utf8").trim();
  const all = outputs.join("\n").toLowerCase();
  for (const s of secrets) assert.ok(!all.includes(s), "a private key appeared in a tool's output");
  assert.ok(!all.includes(phraseWords.toLowerCase()), "the phrase appeared in a tool's output");
});
