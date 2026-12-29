// A vault's private credit from buying to leaving, against the pool's own server and contracts on a local chain with
// the code USDG and the SLH-DSA verifier have on Robinhood Chain. Only the model provider is played.
// Needs Rust, leanVM and Foundry, as private-credit/README.md says, and `forge build`; skipped without CREDIT_STAND=1.
import { spawn, spawnSync } from "node:child_process";
import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { hostname, tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import type { Hex } from "viem";
import { creditPool } from "../src/index.ts";
import { VaultCredit, creditCall, creditNoteOf } from "../src/credit/index.ts";
import { lockFile } from "../src/credit/files.ts";
import { startStand, type Stand } from "./stand.ts";

const on = process.env.CREDIT_STAND === "1";
const AMOUNT = 5_000_000n;
let stand: Stand;
let dir: string;

before(async () => {
  if (!on) return;
  dir = mkdtempSync(join(tmpdir(), "credit-"));
  stand = await startStand();
});
after(() => {
  if (!on) return;
  stand.stop();
  rmSync(dir, { recursive: true, force: true });
});

const open = (name: string, server?: string, fetch?: typeof globalThis.fetch) => new VaultCredit({ dir: join(dir, name), vault: stand.at.vault, rpcUrl: stand.at.rpc, pool: stand.pool(server), fetch });
/** A purchase that is final, and seen by the server. */
async function bought(credit: VaultCredit, amount = AMOUNT) {
  await stand.tell({ fund: Number(amount) });
  const { note, action } = await credit.buy(amount);
  await stand.send(action);
  await stand.tell({ pass: 0 });
  await stand.seen();
  return note;
}
/** Settles, as often as the server asks the provider for a cost. */
async function settled(credit: VaultCredit) {
  for (let tries = 0; ; tries++) {
    const [done] = await credit.finish();
    if (!done || done.stage === "settled") return done;
    assert.ok(tries < 60, `still ${done.stage}`);
    await stand.seen();
  }
}
const question = (o: Record<string, unknown> = {}) => ({ model: stand.at.model, messages: [{ role: "user", content: "hi" }], maxTokens: 30_000, ...o });

test("a vault's credit from buying to closing", { skip: !on, timeout: 300_000 }, async () => {
  const credit = open("one");
  assert.deepEqual(await credit.notes(), []);
  await assert.rejects(credit.session(), /bought no credit/);
  assert.throws(() => credit.buy(1_999_999n), /2 USDG to 25 USDG/);
  assert.throws(() => credit.buy(25_000_001n), /2 USDG to 25 USDG/);

  await stand.tell({ fund: Number(AMOUNT) });
  const bought = await credit.buy(AMOUNT);
  assert.equal(bought.note, 0);
  const call = creditCall(bought.action.data);
  assert.ok(call.op === "deposit" && call.amount === AMOUNT);
  await stand.send(bought.action);
  assert.equal(await stand.balance(), 0n);
  // Not final yet.
  const [fresh] = await credit.notes();
  assert.deepEqual([fresh!.index, fresh!.waiting, fresh!.covers], [null, true, false]);
  await stand.tell({ pass: 0 });
  await stand.seen();
  const [note] = await credit.notes();
  assert.deepEqual([note!.index, note!.left, note!.covers], [0, AMOUNT, true]);
  for (const file of credit.backup) assert.equal(statSync(file).mode & 0o777, 0o600);

  await stand.tell({ usd: 0.25 });
  const answer = await credit.ask(question());
  assert.deepEqual([answer.text, answer.cost], ["hello", 250_000]);
  const session = await credit.session();
  // Another program on this machine goes on with the same session, and both count.
  const other = open("one");
  assert.deepEqual(await other.session(), session);
  await Promise.all([credit.ask(question()), other.ask(question())]);
  assert.deepEqual(await credit.finish(), [{ note: 0, stage: "settled", cost: 750_000n, left: AMOUNT - 750_000n, overcharged: false }]);
  assert.deepEqual(await credit.finish(), []);

  // The call holds more than the session has left, so it is asked in the next one.
  await stand.tell({ usd: 0.9 });
  for (const _ of [1, 2]) await credit.ask(question({ maxTokens: 95_000 }));
  const before = (await credit.session()).key;
  await stand.tell({ usd: 0.6 });
  await credit.ask(question({ maxTokens: 60_000 }));
  assert.notEqual((await credit.session()).key, before);

  const closed = await credit.close(0);
  assert.equal(closed.payout, AMOUNT - 750_000n - 1_800_000n - 600_000n);
  // Asked for again before it was sent, it is given again.
  assert.equal((await credit.close(0)).payout, closed.payout);
  await stand.send(closed.action);
  assert.equal(await stand.balance(), closed.payout);
  assert.equal(await creditNoteOf(stand.client, 0, stand.at.pool), null);
  await assert.rejects(credit.session(), /no note covers/);
});

test("a session that ran out, and one whose costs were not all seen", { skip: !on, timeout: 300_000 }, async () => {
  const credit = open("one");
  await stand.tell({ fund: Number(AMOUNT), usd: 0.1 });
  const { note, action } = await credit.buy(AMOUNT);
  await stand.send(action);
  await stand.tell({ pass: 0 });
  await stand.seen();
  await credit.ask(question());
  const first = await credit.session();
  await stand.tell({ age: 700 });
  await stand.seen();
  // Its key is refused, and the next session opened without a word.
  assert.equal((await credit.ask(question())).text, "hello");
  assert.notEqual((await credit.session()).key, first.key);

  // An answer without its cost: what the server charges is not called too much.
  await stand.tell({ breaks: true });
  await assert.rejects(credit.ask(question()), /broke off/);
  await stand.tell({ breaks: false });
  await credit.shared(await credit.session());
  const last = (await settled(credit))!;
  assert.equal(last.overcharged, null);

  // Without the server: from the seed and the state alone.
  const alone = open("one", "http://127.0.0.1:1");
  const escape = await alone.escape(note);
  assert.deepEqual([escape.payout, escape.unsettled], [last.left, false]);
  await stand.send(escape.action);
  assert.equal((await creditNoteOf(stand.client, escape.index, stand.at.pool))!.escape!.payout, last.left);
});

test("what goes wrong on the way of one session does not stop the next", { skip: !on, timeout: 300_000 }, async () => {
  let wrong: (url: string, init: RequestInit | undefined) => Promise<Response | undefined> = async () => undefined;
  const credit = open("wrong", undefined, async (url, init) => (await wrong(String(url), init)) ?? fetch(url, init));
  await stand.tell({ usd: 0.1 });
  await bought(credit);
  // The key of a session is lost on its way, and asked for again only once the session is over.
  wrong = async (url, init) => (url.endsWith("/v1/session") ? (await fetch(url, init), Response.json({ error: "lost" }, { status: 502 })) : undefined);
  await assert.rejects(credit.ask(question()), /lost/);
  wrong = async () => undefined;
  await stand.tell({ age: 700 });
  await stand.seen();
  assert.equal((await credit.ask(question())).text, "hello");

  // Another program holds the credit for longer than the answer waits. The answer is paid for, and given.
  const lock = join(dirname(credit.backup[0]!), "lock");
  wrong = async (url) => {
    if (url.endsWith("/chat/completions")) await lockFile(lock, 0).then((held) => setTimeout(held.release, 22_000));
    return undefined;
  };
  assert.equal((await credit.ask(question())).text, "hello");
  wrong = async () => undefined;
  await new Promise((r) => setTimeout(r, 3_000));
  // Its cost was not written down, so what the server charges is not called too much.
  assert.deepEqual([(await settled(credit))!.cost, credit.overcharged], [200_000n, []]);

  // A session that was ended is not handed out again, though the server has not signed what is left.
  const first = await credit.session();
  wrong = async (url, init) => (url.endsWith("/v1/status") ? Response.json({ stage: "ended" }) : undefined);
  assert.equal((await credit.finish())[0]!.stage, "ended");
  await assert.rejects(credit.session(), /no note covers/);
  wrong = async () => undefined;
  assert.notEqual((await credit.session()).key, first.key);

  // An answer that tells less than the server charges is noticed.
  wrong = async (url, init) => {
    if (!url.endsWith("/chat/completions")) return undefined;
    const said = await fetch(url, init);
    return new Response((await said.text()).replace(/"cost":0\.1\b/g, '"cost":0.02'), { headers: said.headers });
  };
  assert.equal((await credit.ask(question())).cost, 20_000);
  wrong = async () => undefined;
  assert.equal((await settled(credit))!.overcharged, true);
  assert.equal(credit.overcharged.length, 1);
});

test("one purchase whose session cannot be settled does not hold up another", { skip: !on, timeout: 300_000 }, async () => {
  const credit = open("both");
  await bought(credit);
  await credit.ask(question());
  await bought(credit);
  const gone = open("both", "http://127.0.0.1:1");
  const [unknown] = await gone.finish();
  assert.deepEqual([unknown!.note, unknown!.stage], [0, "unknown"]);
  assert.match(unknown!.why!, /the server/);
  await assert.rejects(gone.close(1), /the server/);
  const escape = await gone.escape(1);
  assert.deepEqual([escape.payout, escape.unsettled], [AMOUNT, false]);
  // The same call as the vault itself would make it.
  assert.equal(escape.ownerCall.to, stand.at.pool);
  await stand.send(escape.action);
  await assert.rejects(stand.client.call({ account: stand.at.vault, ...escape.ownerCall }), "it left already");
  const closed = await credit.close(0);
  await stand.client.call({ account: stand.at.vault, ...closed.ownerCall });
  await stand.send(closed.action);
});

// Kills a process that asks and settles just before and just after each of its requests, which is on either side of
// each time it keeps its state. The next process must go on, and pay for the calls that were made and nothing else.
test("a process that is killed at any step", { skip: !on || process.env.CREDIT_KILL !== "1", timeout: 3_000_000 }, async () => {
  const all = creditPool.limit;
  const credit = open("killed");
  await stand.tell({ fund: Number(all), usd: 0.01 });
  await stand.send((await credit.buy(all)).action);
  await stand.tell({ pass: 0 });
  await stand.seen();
  const first = (await stand.tell({})).calls;
  const program = fileURLToPath(new URL("./creditKilled.ts", import.meta.url));
  let [step, killed] = [Number(process.env.CREDIT_KILL_FROM ?? 0), true];
  while (killed) {
    const task = { dir: join(dir, "killed"), vault: stand.at.vault, rpcUrl: stand.at.rpc, pool: { ...stand.pool(), cap: undefined, limit: undefined }, question: question(), step: step++ };
    // Every other time the session is over before another process comes.
    const age = step % 2 === 0 ? 700 : 0;
    const child = spawn(process.execPath, ["--experimental-strip-types", "--no-warnings", program, JSON.stringify(task)], { stdio: "inherit" });
    killed = await new Promise((resolve) => child.once("exit", (code, signal) => (assert.ok(signal === "SIGKILL" || code === 0), resolve(signal === "SIGKILL"))));
    await stand.tell({ age });
    let left: bigint | undefined;
    for (let tries = 0; left === undefined; tries++) {
      assert.ok(tries < 30, `stuck after step ${step - 1}`);
      const settled = await credit.finish();
      if (settled.length === 0 || settled.every((s) => s.stage === "settled")) left = (await credit.notes())[0]!.left;
      else await stand.seen();
    }
    // One question more, on what the killed process left behind.
    await credit.ask(question());
    const last = await settled(credit);
    const calls = (await stand.tell({})).calls - first;
    assert.equal(last!.left, all - 10_000n * BigInt(calls), `after step ${step - 1}`);
    console.log(`step ${step - 1}: ${killed ? "killed" : "ended"}, ${calls} calls paid, nothing else`);
  }
  assert.ok(step > 20);
  assert.deepEqual(credit.overcharged, []);
});

test("what comes back from the seed alone", { skip: !on, timeout: 300_000 }, async () => {
  const credit = open("two");
  await stand.tell({ fund: Number(AMOUNT), usd: 0.1 });
  const lost = await credit.buy(AMOUNT).catch((err: Error) => err);
  assert.ok(!(lost instanceof Error));
  await stand.send(lost.action);
  await stand.tell({ pass: 0 });
  await stand.seen();
  await credit.ask(question());
  await credit.finish();
  const [seed, state] = credit.backup as [string, string];
  rmSync(state);
  // Without the server it is known that there is a purchase, and not what is left of it.
  const [there] = await open("two", "http://127.0.0.1:1").notes();
  assert.deepEqual([there!.unsure, there!.covers], [true, false]);
  assert.equal((await credit.ask(question())).text, "hello");
  await credit.finish();
  rmSync(state);
  const found = await credit.notes();
  assert.deepEqual([found[0]!.left, found[0]!.recovered, found[0]!.covers], [AMOUNT - 200_000n, true, true]);
  // An older copy of the state does not know of a later purchase, and is not taken for all there is.
  const copy = readFileSync(state);
  await bought(credit);
  writeFileSync(state, copy);
  assert.deepEqual((await credit.notes()).map((note) => [note.left, note.covers]), [[AMOUNT - 200_000n, true], [AMOUNT, true]]);
  assert.match(readFileSync(seed, "utf8"), /^0x[0-9a-f]{64}\n$/);
  chmodSync(seed, 0o644);
  await assert.rejects(credit.notes(), /open to other users/);
  chmodSync(seed, 0o600);
});

test("the lock of a program that is gone is taken, and no other", async () => {
  const folder = mkdtempSync(join(tmpdir(), "credit-lock-"));
  const path = join(folder, "lock");
  const says = (holder: Record<string, unknown>, seconds = 0) => {
    writeFileSync(path, JSON.stringify(holder));
    const at = new Date(Date.now() - seconds * 1000);
    utimesSync(path, at, at);
  };
  try {
    const held = await lockFile(path, 0);
    await assert.rejects(lockFile(path, 200), /another program works/);
    held.release();
    assert.equal(existsSync(path), false);
    const gone = spawn(process.execPath, ["-e", ""]);
    await new Promise((r) => gone.once("exit", r));
    const [host, token] = [hostname(), "x"];
    // A process that ended; one before this in a container, with its number; one in a container that is no more.
    for (const [holder, seconds] of [[{ pid: gone.pid, host }, 20], [{ pid: process.pid, host }, 20], [{ pid: 1, host: "container" }, 130]] as const) {
      says({ ...holder, token }, seconds);
      // A takeover that was cut off is no hindrance.
      writeFileSync(`${path}.turn`, "");
      utimesSync(`${path}.turn`, new Date(0), new Date(0));
      // Many at once: each gets it, one after the other.
      let inside = 0;
      await Promise.all(
        Array.from({ length: 8 }, async () => {
          const mine = await lockFile(path, 10_000);
          assert.equal(++inside, 1);
          await new Promise((r) => setTimeout(r, 5));
          mine.check();
          inside--;
          mine.release();
        }),
      );
    }
    // One that was just marked is not gone, even if its process cannot be found.
    for (const holder of [{ pid: process.pid, host }, { pid: gone.pid, host }, { pid: 1, host: "another-machine" }]) {
      says({ ...holder, token });
      await assert.rejects(lockFile(path, 200), /another program works/);
    }
    rmSync(path);
    // One that lost its lock neither goes on nor takes it from the other.
    const lost = await lockFile(path, 0);
    says({ pid: 1, host: "another-machine", token });
    assert.throws(() => lost.check(), /took over/);
    lost.release();
    assert.equal(existsSync(path), true);
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
});

test("a file that does not fit on the disk leaves the one before", { skip: process.platform === "win32" }, () => {
  const folder = mkdtempSync(join(tmpdir(), "credit-full-"));
  try {
    const program = `import { replaceFile } from ${JSON.stringify(new URL("../src/credit/files.ts", import.meta.url).href)};
      process.on("SIGXFSZ", () => {});
      replaceFile("state", "whole");
      try { replaceFile("state", "x".repeat(100_000)); } catch (err) { process.exit(7); }`;
    // No file past 16 KB: as on a disk with that much left.
    const { status } = spawnSync("sh", ["-c", 'ulimit -f 16; exec "$0" --experimental-strip-types --no-warnings --input-type=module -e "$1"', process.execPath, program], { cwd: folder });
    assert.deepEqual([status, readFileSync(join(folder, "state"), "utf8")], [7, "whole"]);
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
});

test("what a call of the credit adapter says", () => {
  assert.throws(() => creditCall("0x"), Error);
  const other = `0x${"0".repeat(63)}3${"0".repeat(62)}40${"0".repeat(64)}` as Hex;
  assert.throws(() => creditCall(other), /not an operation/);
});
