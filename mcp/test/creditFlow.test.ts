// Private AI credit from the owner's one approval to every way out, on a fork with the live Gate, lease factory,
// EntryPoint and USDG: the published bundle over stdio, `creditd` with keys of its own, and real model providers. Only
// the pool and its adapter are new, since the live pool holds its server's keys: the bundles run here name those.
//   FORK_RPC=<rpc> CREDITD=<the program> CREDIT_PROVIDERS=<a file with the config's `providers`> npm test
// Needs `forge build`, cast and both packages built; skipped without CREDITD.
import assert from "node:assert/strict";
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { chmodSync, cpSync, mkdtempSync, openSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { encodeAbiParameters, erc20Abi, keccak256, pad, parseEther, toHex, type Abi, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { creditPool, mortise } from "@mortiseagentvault/sdk";
import { startFork } from "../../sdk/test/fork.ts";

const { CREDITD, CREDIT_PROVIDERS } = process.env;
const skip = !CREDITD || !CREDIT_PROVIDERS;
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const DAY = 86_400;
const FEE = 6;

let sdk: typeof import("@mortiseagentvault/sdk");
let f: Awaited<ReturnType<typeof startFork>>;
let dir: string;
let creditd: ChildProcess | undefined;
let beat: NodeJS.Timeout | undefined;
/** One of the first provider's, and one of the last's. */
let models: [string, string];
let pool: Address;
let poolAbi: Abi;
let vault: Address;
let lease: Address;
let chain: Awaited<ReturnType<typeof import("@mortiseagentvault/sdk").leaseChainFor>>;
let env: Record<string, string>;
const [ownerKey, operatorKey] = [generatePrivateKey(), generatePrivateKey()];
const [owner, operator] = [privateKeyToAccount(ownerKey), privateKeyToAccount(operatorKey)];
const open: Client[] = [];
const outputs: string[] = [];

const secret = (name: string, text: string) => {
  writeFileSync(join(dir, name), text, { mode: 0o600 });
  return join(dir, name);
};
const artifact = (path: string) => JSON.parse(readFileSync(new URL(`../../out/${path}`, import.meta.url), "utf8")) as { abi: Abi; bytecode: { object: Hex } };
async function deploy(path: string, args: unknown[]): Promise<Address> {
  const { abi, bytecode } = artifact(path);
  const hash = await f.wallets[0]!.deployContract({ abi, bytecode: bytecode.object, args });
  return (await f.client.waitForTransactionReceipt({ hash })).contractAddress!;
}
/** A copy of a built package that names the pool, adapter and server of this test. */
function named(from: string, to: string, server: string, adapter: Address, block: bigint) {
  cpSync(fileURLToPath(new URL(from, import.meta.url)), join(dir, to), { recursive: true });
  const main = join(dir, to, to === "sdk" ? "index.js" : "main.js");
  let text = readFileSync(main, "utf8");
  for (const [old, now] of [[creditPool.address, pool], [mortise.credit, adapter], [creditPool.server, server], [String(creditPool.fromBlock), String(block)]] as const) {
    assert.equal(text.split(old).length, 2, `${main} names ${old} once`);
    text = text.replace(old, now);
  }
  writeFileSync(main, text);
  return main;
}
const balance = (who = vault) => f.client.readContract({ address: USDG, abi: erc20Abi, functionName: "balanceOf", args: [who] });
/** USDG keeps its balances at slot 1. */
const fund = (amount: bigint, who = vault) =>
  f.test.setStorageAt({ address: USDG, index: keccak256(encodeAbiParameters([{ type: "address" }, { type: "uint256" }], [who, 1n])), value: pad(toHex(amount)) });
async function start(settings = env) {
  const c = new Client({ name: "credit-flow", version: "0" });
  await c.connect(new StdioClientTransport({ command: process.execPath, args: [join(dir, "mcp", "main.js")], env: settings, stderr: "inherit" }));
  open.push(c);
  return async (name: string, args: Record<string, unknown> = {}) => {
    const r = (await c.callTool({ name, arguments: args }, undefined, { timeout: 120_000 })) as { content: { text: string }[]; isError?: boolean };
    const text = r.content[0]!.text;
    outputs.push(text);
    return { error: r.isError === true, text, value: r.isError ? undefined : JSON.parse(text) };
  };
}
type Call = Awaited<ReturnType<typeof start>>;
type SdkCall = Awaited<ReturnType<typeof sdk.requestPlugCalls>>[number];
/** The owner signs once, for all of the calls. */
async function ownerSigns(calls: SdkCall[]) {
  const op = await sdk.buildRootOp(f.client, vault, { kind: "execute", calls }, { root: sdk.singleKeyRoot(owner.address), signers: [sdk.ecdsaRootSigner(0, owner)] });
  assert.equal((await sdk.sendUserOpDirect(f.client, f.wallets[0]!, op)).success, true);
}
const renew = async () => sdk.renewLease(f.client, f.wallets[0]!, lease, await sdk.leaseLinks(f.client, lease, chain, 1));
async function state(call: Call) {
  const { value, text } = await call("mortise_credit_status");
  assert.ok(value, text);
  return value as { credit: { credit: number; leftUsd: string; state: string }[]; mayBuy: { missing?: string[]; capLeftUsd?: string }; models: unknown };
}
/** Buys, and waits until it is final and good for sessions. */
async function buy(call: Call, amount = "5000000") {
  const bought = await call("mortise_credit_buy", { amount });
  assert.equal(bought.value?.status, "confirmed", bought.text);
  assert.match((await state(call)).credit.at(-1)!.state, /good for sessions once it is final/);
  await f.test.mine({ blocks: 100 });
  // The server looks at the chain every two seconds.
  await new Promise((r) => setTimeout(r, 5_000));
  assert.equal((await state(call)).credit.at(-1)!.state, "good for sessions");
}
/** Closes, which the server signs once it knows what the session's calls cost, and tells what came back. */
async function close(call: Call) {
  let closed = await call("mortise_credit_close");
  for (let tries = 0; closed.error || closed.value.status === "pending"; tries++) {
    assert.ok(tries < 200 && (!closed.error || /not settled yet/.test(closed.text)), closed.text);
    await new Promise((r) => setTimeout(r, 3_000));
    closed = await call("mortise_credit_close");
  }
  return Number(closed.value.backUsd);
}
const free = () =>
  new Promise<number>((resolve) => {
    const server = createServer().listen(0, "127.0.0.1", () => {
      const { port } = server.address() as AddressInfo;
      server.close(() => resolve(port));
    });
  });

before(async () => {
  if (skip) return;
  dir = mkdtempSync(join(tmpdir(), "credit-flow-"));
  f = await startFork();
  // The server does not serve from a chain that stands still.
  beat = setInterval(() => void f.test.mine({ blocks: 1 }).catch(() => undefined), 3_000);

  const keys = execFileSync(CREDITD!, ["keygen", join(dir, "seed")], { encoding: "utf8" }).trim().split("\n").map((line) => line.split(/\s+/)[1] as Hex);
  const block = await f.client.getBlockNumber();
  poolAbi = artifact("MortiseCreditPool.sol/MortiseCreditPool.json").abi;
  pool = await deploy("MortiseCreditPool.sol/MortiseCreditPool.json", [USDG, mortise.slhDsa128s, f.accounts[6]!.address, ...keys, creditPool.cap, creditPool.limit, 30 * DAY, 7 * DAY]);
  const adapter = await deploy("CreditAdapter.sol/CreditAdapter.json", [pool]);

  const password = randomBytes(16).toString("hex");
  execFileSync("cast", ["wallet", "new", dir, "sender"], { env: { ...process.env, CAST_PASSWORD: password } });
  chmodSync(join(dir, "sender"), 0o600);
  const sender = JSON.parse(readFileSync(join(dir, "sender"), "utf8")).address as string | undefined;
  const files = { keystore: join(dir, "sender"), password: secret("sender.pass", password) };
  const address = sender ? (`0x${sender.replace(/^0x/, "")}` as Address) : (execFileSync("cast", ["wallet", "address", "--keystore", files.keystore, "--password-file", files.password], { encoding: "utf8" }).trim() as Address);
  await f.test.setBalance({ address, value: parseEther("1") });

  const providers = JSON.parse(readFileSync(CREDIT_PROVIDERS!, "utf8")) as { models: string[] }[];
  models = [providers[0]!.models[0]!, providers.at(-1)!.models[0]!];
  const listen = `127.0.0.1:${await free()}`;
  const config = { listen, pool, fromBlock: Number(block), poll: 2, store: join(dir, "credit.db"), seed: join(dir, "seed"), rpc: secret("rpc", f.url), sender: files, providers, fee: FEE };
  const log = openSync(join(dir, "creditd.log"), "w");
  creditd = spawn(CREDITD!, ["serve", secret("config.json", JSON.stringify(config))], { stdio: ["ignore", log, log] });
  for (let tries = 0; !(await fetch(`http://${listen}/v1/models`).then((r) => r.ok, () => false)); tries++) {
    assert.ok(tries < 120 && creditd.exitCode === null, readFileSync(join(dir, "creditd.log"), "utf8"));
    await new Promise((r) => setTimeout(r, 500));
  }

  sdk = (await import(pathToFileURL(named("../../sdk/dist", "sdk", `http://${listen}`, adapter, block)).href)) as typeof sdk;
  named("../dist", "mcp", `http://${listen}`, adapter, block);

  // A vault whose owner named the agent's lease and allowed it nothing yet.
  const root = sdk.singleKeyRoot(owner.address);
  vault = await sdk.predictVault(f.client, root, 7n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.5") });
  await f.test.setBalance({ address: operator.address, value: parseEther("1") });
  const number = await sdk.nextLeaseNumber(f.client, vault, operator.address);
  chain = await sdk.leaseChainFor(f.client, sdk.generateLeaseSecret(), { vault, operator: operator.address, number, step: 3600n, maxAhead: 7200n, kill: true });
  const setup = await sdk.leaseSetup(f.client, chain, (await f.client.getBlock()).timestamp + BigInt(60 * DAY));
  lease = setup.lease;
  const op = await sdk.buildRootOp(f.client, vault, { kind: "execute", calls: setup.calls }, { root, signers: [sdk.ecdsaRootSigner(0, owner)], create: { salt: 7n } });
  assert.equal((await sdk.sendUserOpDirect(f.client, f.wallets[0]!, op)).success, true);
  await renew();
  await fund(20_000_000n);
  env = {
    PATH: process.env.PATH ?? "",
    MORTISE_VAULT: vault,
    MORTISE_LEASE: lease,
    MORTISE_AGENT_KEY_FILE: secret("operator.key", operatorKey),
    MORTISE_RPC_URL_FILE: secret("rpc.url", f.url),
    MORTISE_CREDIT_DIR: join(dir, "credit"),
  };
});
after(async () => {
  if (skip) return;
  clearInterval(beat);
  for (const c of open) await c.close().catch(() => undefined);
  creditd?.kill("SIGKILL");
  f?.stop();
  if (dir) rmSync(dir, { recursive: true, force: true });
});

test("the owner approves one link, and the agent buys, asks and closes through its lease", { skip, timeout: 1_200_000 }, async () => {
  const call = await start();
  assert.match((await call("mortise_credit_ask", { model: models[0], prompt: "hi" })).text, /no credit yet/);
  assert.deepEqual((await state(call)).mayBuy.missing, ["the credit adapter", "the credit pool as its market", "a cap of at least 2 USDG"]);
  const early = await call("mortise_credit_buy");
  assert.match(early.text, /; nothing was bought/);

  const plug = { adapter: "credit", caps: [{ token: USDG, amount: "25", days: 30 }] };
  const asked = await call("mortise_request_change", { plugs: [plug], note: "Private AI credit" });
  assert.equal(asked.error, false, asked.text);
  const link = /https:\/\/\S+#r=[A-Za-z0-9_-]+/.exec(asked.value.link ?? asked.text)![0];
  // What the owner's app does with it.
  const { request, signer } = await sdk.readRequest(new URL(link).hash, Math.floor(Date.now() / 1000));
  assert.ok(request.kind === "change" && request.vault === vault && request.actor === lease && signer === operator.address);
  await ownerSigns((await Promise.all(request.plugs.map((p) => sdk.requestPlugCalls(f.client, request.actor, p)))).flat());
  assert.deepEqual((await state(call)).mayBuy, { capLeftUsd: "25" });

  await buy(call);
  assert.equal(await balance(), 15_000_000n);
  assert.equal((await state(call)).mayBuy.capLeftUsd, "20");
  assert.match((await call("mortise_credit_buy")).text, /holds credit already/);

  const began = Date.now();
  let said = await call("mortise_credit_ask", { model: models[0], prompt: "Name one tree. One word.", maxTokens: 1000 });
  while (said.value?.status === "pending") said = await call("mortise_credit_ask", { id: said.value.id });
  assert.ok(said.value?.answer, said.text);
  console.log(`${models[0]} answered ${JSON.stringify(said.value.answer)} for ${said.value.costUsd} USD, ${Date.now() - began} ms after it was asked in a new session`);

  // The same session for another program.
  const session = (await call("mortise_credit_session")).value;
  assert.equal(statSync(session.keyFile).mode & 0o777, 0o600);
  const key = readFileSync(session.keyFile, "utf8");
  const other = await fetch(`${session.baseUrl}/chat/completions`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${key}` },
    body: JSON.stringify({ model: models[1], messages: [{ role: "user", content: "Name one river. One word." }], max_tokens: 1000 }),
  });
  const told = await other.text();
  assert.equal(other.status, 200, told);
  const { choices, usage } = JSON.parse(told);
  console.log(`${models[1]} answered ${JSON.stringify(choices[0].message.content)} for ${usage?.cost ?? "an untold number of"} USD, asked by another program in the same session`);

  const back = await close(call);
  assert.ok(back < 5 && back >= 4.9, String(back));
  console.log(`${back} of 5 USDG came back to the vault`);
  assert.equal(await balance(), 15_000_000n + BigInt(Math.round(back * 1e6)));
  assert.deepEqual((await state(call)).credit, []);
  assert.ok(!outputs.join("\n").includes(key) && !outputs.join("\n").includes(operatorKey.slice(2)));
});

test("an agent makes its own post-quantum vault with credit in it, and pays for a model with no owner at hand", { skip, timeout: 1_200_000 }, async () => {
  const call = await start({ PATH: env.PATH!, MORTISE_RPC_URL_FILE: env.MORTISE_RPC_URL_FILE!, MORTISE_HOME: join(dir, "home") });
  const { agent } = (await call("mortise_setup_keys")).value;
  await f.test.setBalance({ address: agent, value: parseEther("1") });
  // The gas tank does not pay in the last minutes of a UTC day.
  const left = DAY - (Number((await f.client.getBlock()).timestamp) % DAY);
  if (left < 1_800) await f.test.increaseTime({ seconds: left + 60 });
  const plugs = [{ adapter: "credit", caps: [{ token: USDG, amount: "25", days: 30 }] }];
  const made = await call("mortise_create_vault", { human: f.accounts[5]!.address, plugs, confirm: true });
  assert.equal(made.error, false, made.text);
  const own: Address = made.value.vault;
  assert.deepEqual((await state(call)).mayBuy, { capLeftUsd: "25" });
  await fund(5_000_000n, own);
  await buy(call);
  let said = await call("mortise_credit_ask", { model: models[1], prompt: "Name one bird. One word.", maxTokens: 1000 });
  while (said.value?.status === "pending") said = await call("mortise_credit_ask", { id: said.value.id });
  assert.ok(said.value?.answer, said.text);
  const back = await close(call);
  console.log(`${models[1]} answered ${JSON.stringify(said.value.answer)} to an agent that runs its own vault; ${back} of 5 USDG came back`);
  assert.ok(back < 5 && back >= 4.9);
  assert.equal(await balance(own), BigInt(Math.round(back * 1e6)));
});

test("an agent whose lease ran out hands its owner the call that closes", { skip, timeout: 600_000 }, async () => {
  await renew();
  const call = await start();
  await buy(call, "2000000");
  const before = await balance();
  await f.test.increaseTime({ seconds: 7300 });
  await f.test.mine({ blocks: 1 });
  const refused = await call("mortise_credit_close");
  assert.match(refused.text, /LeaseExpired.*the vault's owner can/);
  const { to, value, data } = JSON.parse(readFileSync(refused.text.split(" is in ")[1]!, "utf8"));
  await ownerSigns([{ to, value: BigInt(value), data }]);
  assert.equal((await balance()) - before, 2_000_000n);
  assert.deepEqual((await state(call)).credit, []);
});

test("the agent leaves without the credit server", { skip, timeout: 600_000 }, async () => {
  await renew();
  const call = await start();
  await buy(call, "2000000");
  const before = await balance();
  creditd!.kill("SIGKILL");
  await new Promise((r) => creditd!.once("exit", r));
  assert.match((await call("mortise_credit_close")).text, /nothing was sent/);
  const left = await call("mortise_credit_escape");
  assert.deepEqual([left.value?.status, left.value?.paysUsd], ["confirmed", "2"], left.text);
  const { credit, models } = await state(call);
  assert.match(credit[0]!.state, /the pool pays 2 USDG after/);
  assert.match(String(models), /does not tell/);
  // After the pool's window anyone may send the last step.
  await f.test.increaseTime({ seconds: 7 * DAY + 60 });
  await f.test.mine({ blocks: 1 });
  const hash = await f.wallets[1]!.writeContract({ address: pool, abi: poolAbi, functionName: "finish", args: [3n] });
  assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");
  assert.equal((await balance()) - before, 2_000_000n);
});
