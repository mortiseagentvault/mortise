// The MCP server as a quantum agent: a MortiseQuantumAgent signed by a hash-based key from a backup phrase, its
// calls sent by a relayer. Real server over stdio, live contracts on a mainnet fork.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { spawn } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { parseEther, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  ETH,
  HSS_LEAD,
  NEVER,
  buildRootOp,
  ecdsaRootSigner,
  gate,
  generateQuantumPhrase,
  hssKeyFromPhrase,
  HssSigner,
  markets,
  mortise,
  predictCosignedAgent,
  predictVault,
  quantumAgentStatus,
  sendUserOpDirect,
  singleKeyRoot,
} from "@mortiseagentvault/sdk";
import { startFork } from "../../sdk/test/fork.ts";

const MAIN = fileURLToPath(new URL("../dist/main.js", import.meta.url));

/**
 * Runs the server to its exit without blocking this process. The fork's RPC forwarder runs in this process, so a
 * spawnSync here would stop it answering anvil, and any read anvil has to fetch from the RPC would time out.
 */
function runMain(args: string[], env: NodeJS.ProcessEnv, timeout: number): Promise<{ status: number | null; stdout: string; stderr: string }> {
  return new Promise((resolve, reject) => {
    const c = spawn(process.execPath, [MAIN, ...args], { env });
    let stdout = "";
    let stderr = "";
    c.stdout.setEncoding("utf8").on("data", (d: string) => (stdout += d));
    c.stderr.setEncoding("utf8").on("data", (d: string) => (stderr += d));
    const t = setTimeout(() => c.kill("SIGTERM"), timeout);
    c.on("error", (e) => {
      clearTimeout(t);
      reject(e);
    });
    c.on("close", (status) => {
      clearTimeout(t);
      resolve({ status, stdout, stderr });
    });
    c.stdin.end();
  });
}
const DAY = 86_400n;

let f: Awaited<ReturnType<typeof startFork>>;
let vault: Address;
let agent: Address;
const ownerKey = generatePrivateKey();
const relayerKey = generatePrivateKey();
const phrase = generateQuantumPhrase();
const dir = mkdtempSync(join(tmpdir(), "mortise-mcp-q-"));

function file(name: string, text: string) {
  const p = join(dir, name);
  writeFileSync(p, text + "\n");
  chmodSync(p, 0o600);
  return p;
}

const env = (stateDir: string, extra: Record<string, string> = {}) => ({
  PATH: process.env.PATH ?? "",
  MORTISE_VAULT: vault,
  MORTISE_RPC_URL: f.url,
  MORTISE_QUANTUM_PHRASE_FILE: file("phrase", phrase),
  MORTISE_QUANTUM_STATE_DIR: join(dir, stateDir),
  MORTISE_RELAYER_KEY_FILE: file("relayer.key", relayerKey),
  ...extra,
});

async function connect(e: Record<string, string>) {
  const transport = new StdioClientTransport({ command: process.execPath, args: [MAIN], env: e, stderr: "pipe" });
  const client = new Client({ name: "mortise-test", version: "0" });
  await client.connect(transport);
  return client;
}

async function call(client: Client, name: string, args: Record<string, unknown> = {}) {
  const r = (await client.callTool({ name, arguments: args })) as { content: { text: string }[]; isError?: boolean };
  const text = r.content.map((c) => c.text).join("");
  return { isError: r.isError === true, text, value: r.isError ? undefined : JSON.parse(text) };
}

before(async () => {
  f = await startFork();
  const owner = privateKeyToAccount(ownerKey);
  const root = singleKeyRoot(owner.address);
  vault = await predictVault(f.client, root, 21n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.05") });
  await f.test.setBalance({ address: privateKeyToAccount(relayerKey).address, value: parseEther("1") });
  // A co-signed agent (v1.1) whose co-signer is the relayer.
  agent = await predictCosignedAgent(f.client, privateKeyToAccount(relayerKey).address, new HssSigner(hssKeyFromPhrase(phrase, 0)).publicKey());
  const op = await buildRootOp(
    f.client,
    vault,
    {
      kind: "execute",
      calls: [
        gate.setAgent(agent, NEVER),
        gate.setAdapterAccess(agent, mortise.weth, true),
        gate.setMarket(mortise.weth, markets.weth(), true),
        gate.setCap(agent, ETH, parseEther("0.01"), DAY),
      ],
    },
    { root, signers: [ecdsaRootSigner(0, owner)], create: { salt: 21n } },
  );
  assert.equal((await sendUserOpDirect(f.client, f.wallets[0]!, op)).success, true);
});
after(() => f?.stop());

test("a quantum agent is created on first start and acts through its relayer, inside its limits", async () => {
  const client = await connect(env("state-a"));
  try {
    const v = await call(client, "mortise_vault");
    assert.equal(v.isError, false, v.text);
    assert.equal(v.value.agent.kind, "quantum");
    assert.equal(v.value.agent.address, agent);
    const p = await call(client, "mortise_permissions");
    assert.equal(p.value.live, true);

    const r = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1000000000000000" }] });
    assert.equal(r.isError, false, r.text);
    assert.equal(r.value.status, "confirmed");
    assert.equal(r.value.executed.length, 1);
    assert.equal((await quantumAgentStatus(f.client, agent)).nextIndex, 1);

    // Over the cap: refused before signing, so the key spends nothing.
    const over = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "20000000000000000" }] });
    assert.equal(over.isError, true);
    assert.match(over.text, /CapExceeded/);
    assert.equal((await quantumAgentStatus(f.client, agent)).nextIndex, 1);
  } finally {
    await client.close();
  }
});

test("on a machine without the key's record it refuses to start unless told it is a restore", async () => {
  const r = await runMain([], env("state-b"), 120_000);
  assert.notEqual(r.status, 0);
  assert.match(r.stdout + r.stderr, /MORTISE_QUANTUM_RESTORE=1/);

  const client = await connect(env("state-b", { MORTISE_QUANTUM_RESTORE: "1" }));
  try {
    const x = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1000" }] });
    assert.equal(x.isError, false, x.text);
    // The retiring transaction is counted first, so this restore is number 1 and starts 2 * HSS_LEAD past the agent's index.
    assert.equal((await quantumAgentStatus(f.client, agent)).nextIndex, 1 + 2 * HSS_LEAD + 1);
  } finally {
    await client.close();
  }
  // Left set by mistake: a working record is never restored over.
  const again = await runMain([], env("state-b", { MORTISE_QUANTUM_RESTORE: "1" }), 120_000);
  assert.notEqual(again.status, 0);
  assert.match(again.stdout + again.stderr, /for one start only/);
});

test("only the co-signer's key starts the agent: another relayer key is refused, and cannot take the phrase's key for a new agent", async () => {
  const other = file("other.key", generatePrivateKey());
  const named = await runMain([], env("state-d", { MORTISE_RELAYER_KEY_FILE: other, MORTISE_QUANTUM_AGENT: agent }), 120_000);
  assert.notEqual(named.status, 0);
  assert.match(named.stdout + named.stderr, /not the agent's co-signer/);
  // Without the agent's address the other key predicts another agent; the phrase's key is this agent's current key,
  // so the server names it instead of making a new one.
  const fresh = await runMain([], env("state-d", { MORTISE_RELAYER_KEY_FILE: other }), 120_000);
  assert.notEqual(fresh.status, 0);
  assert.match(fresh.stdout + fresh.stderr, new RegExp(`set MORTISE_QUANTUM_AGENT=${agent}`, "i"));
});

test("refuses a relayer key that is a root key of the vault, and both kinds of agent at once", async () => {
  const r = await runMain([], env("state-c", { MORTISE_RELAYER_KEY_FILE: file("root.key", ownerKey) }), 120_000);
  assert.notEqual(r.status, 0);
  assert.match(r.stdout + r.stderr, /root key/);
  const both = await runMain([], env("state-c", { MORTISE_AGENT_KEY_FILE: file("a.key", generatePrivateKey() as Hex) }), 60_000);
  assert.notEqual(both.status, 0);
  assert.match(both.stdout + both.stderr, /not both/);
});

test("quantum-new makes an agent's keys that the server then starts with", async () => {
  const home = join(dir, "new-agent");
  const r = await runMain(["quantum-new", home], { PATH: process.env.PATH ?? "", MORTISE_RPC_URL: f.url }, 120_000);
  assert.equal(r.status, 0, r.stderr);
  const phraseFile = join(home, "agent.phrase");
  const keyFile = join(home, "relayer.key");
  for (const p of [phraseFile, keyFile]) assert.equal(statSync(p).mode & 0o777, 0o600);
  assert.equal(statSync(home).mode & 0o777, 0o700);
  assert.equal(statSync(join(home, "hss")).mode & 0o777, 0o700);
  const newPhrase = readFileSync(phraseFile, "utf8").trim();
  assert.equal(newPhrase.split(" ").length, 24);
  // The phrase itself is never printed.
  assert.ok(!r.stdout.includes(newPhrase.split(" ").slice(0, 3).join(" ")));
  const relayer = privateKeyToAccount(readFileSync(keyFile, "utf8").trim() as Hex).address;
  const newAgent = await predictCosignedAgent(f.client, relayer, new HssSigner(hssKeyFromPhrase(newPhrase, 0)).publicKey());
  assert.match(r.stdout, new RegExp(`Agent address +${newAgent}`));
  assert.match(r.stdout, new RegExp(`Relayer address +${relayer}`));

  // Never replaces keys that exist.
  const again = await runMain(["quantum-new", home], { PATH: process.env.PATH ?? "", MORTISE_RPC_URL: f.url }, 60_000);
  assert.notEqual(again.status, 0);
  assert.match(again.stderr, /already exists/);
  assert.equal(readFileSync(phraseFile, "utf8").trim(), newPhrase);

  // The owner plugs the printed address in; the server starts with the written files and creates the agent.
  await f.test.setBalance({ address: relayer, value: parseEther("1") });
  const owner = privateKeyToAccount(ownerKey);
  const op = await buildRootOp(f.client, vault, { kind: "execute", calls: [gate.setAgent(newAgent, NEVER)] }, { root: singleKeyRoot(owner.address), signers: [ecdsaRootSigner(0, owner)] });
  assert.equal((await sendUserOpDirect(f.client, f.wallets[0]!, op)).success, true);
  const client = await connect({
    PATH: process.env.PATH ?? "",
    MORTISE_VAULT: vault,
    MORTISE_RPC_URL: f.url,
    MORTISE_QUANTUM_PHRASE_FILE: phraseFile,
    MORTISE_QUANTUM_STATE_DIR: join(home, "hss"),
    MORTISE_RELAYER_KEY_FILE: keyFile,
  });
  try {
    const v = await call(client, "mortise_vault");
    assert.equal(v.isError, false, v.text);
    assert.equal(v.value.agent.address, newAgent);
    assert.equal(v.value.agent.kind, "quantum");
  } finally {
    await client.close();
  }
});
