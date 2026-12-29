// The credit tools, asked over MCP, against the pool's own server and contracts on a local chain (sdk/test/stand.ts).
// The Gate's part is played: what it allows, and that it sends what the adapter plans. Skipped without CREDIT_STAND=1.
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { VaultCredit, creditNoteOf } from "@mortiseagentvault/sdk/credit";
import { startStand, type Stand } from "../../sdk/test/stand.ts";
import type { Connection } from "../src/config.ts";
import { addCreditTools, type CreditHelpers } from "../src/credit.ts";

const on = process.env.CREDIT_STAND === "1";
let stand: Stand;
let dir: string;
// A chain that begins this long before today: credit bought when it begins has a day and a half left once it caught up.
const SINCE = Math.round(28.5 * 86_400);
let old: Stand;
const open: Client[] = [];
before(async () => {
  if (!on) return;
  dir = mkdtempSync(join(tmpdir(), "mcp-credit-"));
  [stand, old] = [await startStand(), await startStand(SINCE)];
});
after(async () => {
  if (!on) return;
  for (const client of open) await client.close();
  stand.stop();
  old.stop();
  rmSync(dir, { recursive: true, force: true });
});

const text = (value: unknown) => ({ content: [{ type: "text" as const, text: JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v)) }] });
const explain = (err: unknown) => (err instanceof Error ? err.message : String(err));

/** A server with the credit tools of one agent, and a client of it. */
async function agent(o: { server?: string; sends?: boolean; stuck?: boolean; cap?: bigint; dir?: string; stand?: Stand } = {}) {
  const at = o.stand ?? stand;
  const credit = new VaultCredit({ dir: join(dir, o.dir ?? "one"), vault: at.at.vault, rpcUrl: at.at.rpc, pool: at.pool(o.server) });
  const h: CreditHelpers = {
    ok: text,
    fail: (err) => ({ content: [{ type: "text", text: explain(err) }], isError: true }),
    explain,
    act: async (fn, _signal, _then, info) => {
      try {
        return text({ status: o.stuck ? "pending" : "confirmed", transactionHash: await fn({}), ...info });
      } catch (err) {
        return h.fail(err);
      }
    },
    send: async (action, options) => {
      if (o.sends === false) throw new Error("NotAgent");
      options.onSigned?.("0x");
      return o.stuck ? "0x" : at.send(action);
    },
    simulate: async () => {
      if (o.cap === 0n) throw new Error("CapExceeded");
    },
    asks: true,
    allowed: async () => ({ live: o.sends !== false, adapter: o.cap !== 0n, market: true, cap: o.cap ?? 25_000_000n, left: o.cap ?? 25_000_000n }),
  };
  const server = new McpServer({ name: "test", version: "0" });
  addCreditTools(server, { client: at.client, wallet: at.wallet, vault: at.at.vault } as unknown as Connection, credit, h);
  const [a, b] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: "test", version: "0" });
  await Promise.all([server.connect(a), client.connect(b)]);
  open.push(client);
  return async (name: string, args: Record<string, unknown> = {}) => {
    const r = (await client.callTool({ name: `mortise_credit_${name}`, arguments: args })) as { content: { text: string }[]; isError?: boolean };
    const said = r.content[0]!.text;
    return { error: r.isError === true, text: said, value: r.isError ? undefined : JSON.parse(said) };
  };
}
const until = async (what: () => Promise<boolean>) => {
  for (let tries = 0; !(await what()); tries++) {
    assert.ok(tries < 90, "it never came to be");
    await stand.seen();
  }
};

test("an agent buys credit, asks on it, and brings back what is left", { skip: !on, timeout: 300_000 }, async () => {
  const refused = await agent({ cap: 0n });
  assert.match((await refused("buy")).text, /CapExceeded; nothing was bought/);
  const status = (await refused("status")).value;
  assert.deepEqual(status.credit, []);
  assert.deepEqual(status.mayBuy.missing, ["the credit adapter", "a cap of at least 2 USDG"]);
  assert.match(status.mayBuy.ask, /mortise_request_change with plugs \[\{"adapter":"credit","caps":/);
  assert.ok(status.models.some((m: { id: string; promptUsd: number }) => m.id === stand.at.model && m.promptUsd >= 1 && m.promptUsd <= 2));

  // One that is sent and not mined is not sent again, whoever asks and however often.
  const stuck = await agent({ dir: "stuck", stuck: true });
  await stand.tell({ fund: 5_000_000 });
  assert.equal((await stuck("buy")).value.status, "pending");
  for (const again of [stuck, stuck, await agent({ dir: "stuck" })]) assert.match((await again("buy")).text, /5 USDG, sent, and not seen on chain yet; nothing was bought/);
  assert.equal(await stand.balance(), 5_000_000n);

  const call = await agent();
  assert.match((await call("ask", { model: stand.at.model, prompt: "hi" })).text, /no credit yet: buy some with mortise_credit_buy/);
  assert.match((await call("buy", { amount: "1000000" })).text, /2 USDG to 25 USDG; nothing was bought/);
  await stand.tell({ fund: 5_000_000, usd: 0.25 });
  const bought = (await call("buy")).value;
  assert.deepEqual([bought.status, bought.boughtUsd], ["confirmed", "5"]);
  // Seen at once, and not bought twice.
  assert.match((await call("status")).value.credit[0].state, /good for sessions once it is final/);
  assert.match((await call("buy")).text, /holds credit already: 5 USDG, bought/);
  await stand.tell({ pass: 0 });
  await until(async () => (await call("status")).value.credit[0]?.state === "good for sessions");
  assert.match((await call("buy")).text, /holds credit already: 5 USDG/);

  assert.match((await call("ask", { model: stand.at.model })).text, /either prompt or messages/);
  assert.match((await call("ask", { id: "session" })).text, /no answer is on its way/);
  const said = (await call("ask", { model: stand.at.model, prompt: "hi", system: "be short", maxTokens: 30_000 })).value;
  assert.deepEqual([said.answer, said.costUsd], ["hello", "0.25"]);
  const { last } = await stand.tell({});
  assert.deepEqual([last!.messages, last!.stream, last!.max_tokens], [[{ role: "system", content: "be short" }, { role: "user", content: "hi" }], true, 30_000]);

  const session = (await call("session")).value;
  assert.equal(session.baseUrl, `${stand.at.server}/v1`);
  assert.equal(statSync(session.keyFile).mode & 0o777, 0o600);
  const key = readFileSync(session.keyFile, "utf8");
  assert.match(key, /^sk-mortise-/);
  assert.ok(!JSON.stringify(session).includes(key));
  const other = await fetch(`${session.baseUrl}/key`, { headers: { authorization: `Bearer ${key}` } });
  assert.equal(((await other.json()) as { spent: number }).spent, 250_000);

  const closed = (await call("close")).value;
  assert.deepEqual([closed.status, closed.credit, closed.backUsd], ["confirmed", 0, "4.75"]);
  assert.equal(await stand.balance(), 4_750_000n);
  assert.deepEqual((await call("status")).value.credit, []);
  assert.match((await call("close")).text, /no credit to bring back; nothing was sent/);
  assert.match((await call("ask", { model: stand.at.model, prompt: "hi" })).text, /no credit left/);
});

test("credit too small for another session comes back by itself", { skip: !on, timeout: 300_000 }, async () => {
  const call = await agent();
  await stand.tell({ fund: 2_500_000, usd: 0.9 });
  await call("buy", { amount: "2500000" });
  await stand.tell({ pass: 0 });
  await until(async () => (await call("status")).value.credit[0]?.state === "good for sessions");
  await call("ask", { model: stand.at.model, prompt: "hi", maxTokens: 95_000 });
  assert.equal((await call("status")).value.credit[0].state, "in a session, or waiting for the server to sign what its last one cost");
  await stand.tell({ age: 4000 });
  // The session's time is over for the server. This machine's clock says so in an hour, so it is ended here.
  const credit = new VaultCredit({ dir: join(dir, "one"), vault: stand.at.vault, rpcUrl: stand.at.rpc, pool: stand.pool() });
  await credit.finish();
  assert.match((await call("status")).value.credit[0].state, /too old or too small/);

  // One whose Gate refuses it says so, hands the owner the call and loses nothing. The next brings it back when it starts.
  const fired = await agent({ sends: false });
  await until(async () => /The last try to bring it back failed: NotAgent.*the vault's owner can/.test((await fired("status")).value.credit[0].state));
  await agent();
  await until(async () => (await stand.balance()) === 1_600_000n);
  assert.deepEqual((await call("status")).value.credit, []);
});

test("credit is left with when the server is gone, and the pool's last step sent", { skip: !on, timeout: 300_000 }, async () => {
  const call = await agent();
  await stand.tell({ fund: 5_000_000 });
  await call("buy");
  await stand.tell({ pass: 0 });
  await until(async () => (await call("status")).value.credit[0]?.state === "good for sessions");
  const alone = await agent({ server: "http://127.0.0.1:1" });
  assert.match((await alone("close")).text, /nothing was sent/);
  const status = (await alone("status")).value;
  assert.match(status.models, /the credit server does not tell/);
  assert.equal(status.credit[0].leftUsd, "5");
  // The owner of a vault that no longer names the agent gets the call to make.
  const fired = await agent({ server: "http://127.0.0.1:1", sends: false });
  const refused = (await fired("escape")).text;
  assert.match(refused, /NotAgent.*the vault's owner can/);
  const file = refused.split(" is in ")[1]!;
  assert.equal(statSync(file).mode & 0o777, 0o600);
  const { to, value, data } = JSON.parse(readFileSync(file, "utf8"));
  assert.deepEqual([to, value], [stand.at.pool, "0"]);
  await stand.client.call({ account: stand.at.vault, to, data });
  const left = (await alone("escape")).value;
  assert.deepEqual([left.status, left.paysUsd], ["confirmed", "5"]);
  assert.match((await call("status")).value.credit[0].state, /the pool pays 5 USDG after/);
  assert.equal(await stand.balance(), 0n);
});

// What the server does by itself on the last days of credit, whatever became of its last session.
test("old credit comes back by itself, also when the credit server is gone", { skip: !on, timeout: 300_000 }, async () => {
  const names = ["old", "old and alone"];
  const indexes: number[][] = [];
  for (const name of names) {
    const credit = new VaultCredit({ dir: join(dir, name), vault: old.at.vault, rpcUrl: old.at.rpc, pool: old.pool() });
    await old.tell({ fund: 15_000_000 });
    for (const _ of [0, 1, 2]) await old.send((await credit.buy(5_000_000n)).action);
    await old.tell({ pass: 0 });
    indexes.push((await credit.notes()).map((note) => note.index!));
    // The key of one's session never came, and the first question of another failed on its way.
    // As text, since it holds numbers past what JavaScript keeps.
    const steps = ['"shown"', '"requested"', "null"];
    writeFileSync(credit.backup[1]!, readFileSync(credit.backup[1]!, "utf8").replace(/(?<="step":)null/g, () => steps.shift()!));
  }
  await old.tell({ pass: SINCE });
  await old.seen();
  const stands = async (which: number) => {
    const notes = await Promise.all(indexes[which]!.map((index) => creditNoteOf(old.client, index, old.at.pool)));
    return notes.map((note) => (note === null ? "closed" : note.escape ? "escaped" : "open")).join();
  };
  await agent({ stand: old, dir: names[0]! });
  await until(async () => (await stands(0)) === "escaped,closed,closed");
  assert.equal(await old.balance(), 10_000_000n);
  await agent({ stand: old, dir: names[1]!, server: "http://127.0.0.1:1" });
  await until(async () => (await stands(1)) === "escaped,escaped,escaped");
});
