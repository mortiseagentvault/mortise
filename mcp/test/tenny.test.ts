// The Tenny tools of the real MCP server over stdio, with no vault settings at all: TENNY_TEST_URL points at a Tenny
// API (a local one serving real chain data, or the public one); without it the tests are skipped.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const MAIN = fileURLToPath(new URL("../dist/main.js", import.meta.url));
const url = process.env.TENNY_TEST_URL;
const skip = url ? false : "TENNY_TEST_URL is not set";
const tennyVault = "0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70";

async function call(client: Client, name: string, args: Record<string, unknown> = {}) {
  const r = (await client.callTool({ name, arguments: args })) as { content: { type: string; text: string }[]; isError?: boolean };
  const text = r.content.map((c) => c.text).join("");
  let value: any;
  try {
    value = JSON.parse(text);
  } catch {
    value = undefined;
  }
  return { isError: r.isError === true, text, value };
}

test("with no vault settings the server offers the Tenny tools only, and they read the Tenny API", { skip }, async () => {
  const client = new Client({ name: "test", version: "0" });
  await client.connect(new StdioClientTransport({ command: process.execPath, args: [MAIN], env: { PATH: process.env.PATH ?? "", MORTISE_TENNY_URL: url! }, stderr: "ignore" }));
  try {
    const names = (await client.listTools()).tools.map((t) => t.name).sort();
    assert.deepEqual(names, ["mortise_exposure_map", "mortise_tenny_ask", "mortise_tenny_report", "mortise_tenny_status", "mortise_tenny_vault_check"]);
    const s = await call(client, "mortise_tenny_status");
    assert.equal(s.isError, false, s.text);
    assert.ok(s.value.block > 140_000_000);
    const r = await call(client, "mortise_tenny_report");
    assert.ok(r.value.text.startsWith("Tenny daily report"));
    const days = await call(client, "mortise_tenny_report", { list: true });
    assert.ok(days.value.days.includes(r.value.day));
    const maps = await call(client, "mortise_exposure_map", { list: true });
    const m = await call(client, "mortise_exposure_map");
    if (!m.isError) {
      assert.equal(m.value.lowerBound, true);
      assert.doesNotMatch(m.text, /0x[0-9a-fA-F]{40}/);
    } else {
      assert.equal(maps.value.days.length, 0, m.text); // no map before Tenny's first full scan
      assert.match(m.text, /404/);
    }
    const none = await call(client, "mortise_exposure_map", { day: "2001-01-01" });
    assert.equal(none.isError, true);
    assert.match(none.text, /404/);
    const bad = await call(client, "mortise_exposure_map", { day: "../etc" });
    assert.equal(bad.isError, true);
    const v = await call(client, "mortise_tenny_vault_check", { address: tennyVault });
    assert.equal(v.value.lockedPostQuantum, true);
    const a = await call(client, "mortise_tenny_ask", { question: `Is ${tennyVault} locked with post-quantum keys?` });
    assert.equal(a.isError, false, a.text);
    assert.ok(a.value.answer.length > 0);
  } finally {
    await client.close();
  }
});

test("MORTISE_TENNY_URL must be https, or http to this machine", () => {
  const r = spawnSync(process.execPath, [MAIN], { env: { PATH: process.env.PATH ?? "", MORTISE_TENNY_URL: "http://example.com" }, encoding: "utf8", timeout: 30_000, input: "" });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /MORTISE_TENNY_URL must be https/);
});

test("a bad MORTISE_TENNY_URL leaves the Tenny tools out of setup mode and nothing else", async () => {
  const client = new Client({ name: "test", version: "0" });
  const env = { PATH: process.env.PATH ?? "", MORTISE_HOME: mkdtempSync(join(tmpdir(), "tenny-home-")), MORTISE_RPC_URL: "http://127.0.0.1:9", MORTISE_TENNY_URL: "not a url" };
  await client.connect(new StdioClientTransport({ command: process.execPath, args: [MAIN], env, stderr: "ignore" }));
  try {
    const names = (await client.listTools()).tools.map((t) => t.name);
    assert.ok(names.includes("mortise_setup_keys"));
    assert.ok(!names.includes("mortise_tenny_status"));
  } finally {
    await client.close();
  }
});

test("any Mortise setting without a vault is still an error, not Tenny-only mode", () => {
  const r = spawnSync(process.execPath, [MAIN], { env: { PATH: process.env.PATH ?? "", MORTISE_LEASE: "0x10d67377a4EBD29c348e8A78515ba21CDF609a98" }, encoding: "utf8", timeout: 30_000, input: "" });
  assert.notEqual(r.status, 0);
  assert.doesNotMatch(r.stderr, /Tenny tools only/);
});
