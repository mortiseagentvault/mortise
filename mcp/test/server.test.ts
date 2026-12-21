// Runs the real MCP server over stdio, through the official MCP client, against the live Mortise contracts on a
// mainnet fork. The vault is set up with the SDK the way an owner would.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { spawn } from "node:child_process";
import { createServer, type Server } from "node:http";
import { chmodSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { encodeFunctionData, parseEther, publicActions, zeroAddress, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  ETH,
  actions,
  buildRootOp,
  callAdapterSetup,
  callSpec,
  createCallAdapter,
  ecdsaRootSigner,
  erc20Abi,
  external,
  gate,
  gateAbi,
  generateLeaseSecret,
  leaseChainFor,
  leaseLinks,
  leaseSetup,
  markets,
  moduleState,
  nextLeaseNumber,
  ponsClaimSpecs,
  ponsFeeEscrowAbi,
  ponsLaunch,
  ponsMoveFees,
  ponsSplitSetup,
  ponsV3,
  predictCallAdapter,
  renewLease,
  mortise,
  predictVault,
  rateOf,
  root as rootCalls,
  subVaults,
  subVaultsAbi,
  sendUserOpDirect,
  singleKeyRoot,
} from "@mortiseagentvault/sdk";
import { encodePaymentRequiredHeader, decodePaymentSignatureHeader, encodePaymentResponseHeader } from "@x402/core/http";
import { ExactEvmScheme } from "@x402/evm/exact/facilitator";
import { toFacilitatorEvmSigner } from "@x402/evm";
import { startFork } from "../../sdk/test/fork.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
// The tests drive the bundle that is published, so build first.
const MAIN = fileURLToPath(new URL("../dist/main.js", import.meta.url));
const DAY = 86_400n;

let f: Awaited<ReturnType<typeof startFork>>;
let vault: Address;
let ownerKey: Hex;
const agentKey = generatePrivateKey();
const agent = privateKeyToAccount(agentKey);
const dir = mkdtempSync(join(tmpdir(), "mortise-mcp-"));

function keyFile(name: string, key: string, mode: number) {
  const p = join(dir, name);
  writeFileSync(p, key + "\n");
  chmodSync(p, mode);
  return p;
}

/** Starts the server the way an MCP host would and connects a client to it. */
async function connect(env: Record<string, string>) {
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [MAIN],
    env: { PATH: process.env.PATH ?? "", ...env },
    stderr: "pipe",
  });
  const client = new Client({ name: "mortise-test", version: "0" });
  await client.connect(transport);
  return client;
}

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

/** Runs the server to its exit and returns what it printed, for the cases where it must refuse to start. */
async function startAndFail(env: Record<string, string>) {
  const r = await runMain([], { PATH: process.env.PATH ?? "", ...env }, 120_000);
  return { code: r.status, out: r.stdout + r.stderr };
}

async function call(client: Client, name: string, args: Record<string, unknown> = {}) {
  const r = (await client.callTool({ name, arguments: args })) as { content: { type: string; text: string }[]; isError?: boolean };
  const text = r.content.map((c) => c.text).join("");
  return { isError: r.isError === true, text, value: r.isError ? undefined : JSON.parse(text) };
}

/** Sends a root userOp for a one-key root, with the first fork account as bundler. */
async function ownerOp(v: Address, key: Hex, calls: Parameters<typeof buildRootOp>[2], salt?: bigint) {
  const owner = privateKeyToAccount(key);
  const op = await buildRootOp(f.client, v, calls, { root: singleKeyRoot(owner.address), signers: [ecdsaRootSigner(0, owner)], ...(salt === undefined ? {} : { create: { salt } }) });
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, op);
  assert.equal(res.success, true);
}

before(async () => {
  f = await startFork();
  ownerKey = generatePrivateKey();
  const owner = privateKeyToAccount(ownerKey);
  const root = singleKeyRoot(owner.address);
  vault = await predictVault(f.client, root, 11n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.05") });
  await f.test.setBalance({ address: agent.address, value: parseEther("1") });
  const until = (await f.client.getBlock()).timestamp + DAY;
  const dca = await moduleState.dca(f.client, {
    action: actions.weth({ wrap: true, amount: parseEther("0.0001") }),
    keeper: agent.address,
    interval: 3600n,
    firstAt: (await f.client.getBlock()).timestamp,
    runs: 2,
  });
  const op = await buildRootOp(
    f.client,
    vault,
    {
      kind: "execute",
      calls: [
        gate.setAgent(agent.address, until),
        gate.setAdapterAccess(agent.address, mortise.weth, true),
        gate.setMarket(mortise.weth, markets.weth(), true),
        gate.setCap(agent.address, ETH, parseEther("0.01"), DAY),
        gate.setModule(mortise.dca, true, dca),
        gate.setAdapterAccess(mortise.dca, mortise.weth, true),
        gate.setCap(mortise.dca, ETH, parseEther("0.001"), DAY),
        gate.setMinRate(external.weth, USDG, rateOf(10n ** 18n, 10n ** 6n)),
      ],
    },
    { root, signers: [ecdsaRootSigner(0, owner)], create: { salt: 11n } },
  );
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, op);
  assert.equal(res.success, true);
});
after(() => f?.stop());

test("refuses a key file other users can read", async () => {
  const r = await startAndFail({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("open.key", agentKey, 0o644), MORTISE_RPC_URL: f.url });
  assert.notEqual(r.code, 0);
  assert.match(r.out, /chmod 600/);
});

test("refuses the vault's root key", async () => {
  const r = await startAndFail({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("root.key", ownerKey, 0o600), MORTISE_RPC_URL: f.url });
  assert.notEqual(r.code, 0);
  assert.match(r.out, /root key/);
});

test("never prints the RPC URL's key", async () => {
  const url = "http://127.0.0.1:1/v2/SECRETKEY0123456789";
  const r = await startAndFail({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent0.key", agentKey, 0o600), MORTISE_RPC_URL_FILE: keyFile("rpc", url, 0o600) });
  assert.notEqual(r.code, 0);
  assert.doesNotMatch(r.out, /SECRETKEY/);
});

test("an agent works through the tools, inside its limits", async () => {
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    const names = (await client.listTools()).tools.map((t) => t.name).sort();
    assert.deepEqual(names, [
      "mortise_balances",
      "mortise_call_adapters",
      "mortise_creator_fees",
      "mortise_execute",
      "mortise_exposure_map",
      "mortise_min_rate",
      "mortise_pay_x402",
      "mortise_permissions",
      "mortise_quantum_signal",
      "mortise_request_change",
      "mortise_simulate",
      "mortise_tenny_ask",
      "mortise_tenny_report",
      "mortise_tenny_status",
      "mortise_tenny_vault_check",
      "mortise_trigger",
      "mortise_vault",
      "mortise_x402_keys",
      "mortise_x402_reclaim",
      "mortise_x402_refund",
    ]);

    const p = await call(client, "mortise_permissions", { tokens: [external.weth] });
    assert.equal(p.value.live, true);
    assert.equal(p.value.agent, agent.address);
    assert.deepEqual(p.value.adapters.map((a: { name: string }) => a.name), ["weth"]);
    assert.equal(p.value.caps[0].left, parseEther("0.01").toString());

    const over = await call(client, "mortise_simulate", { actions: [{ kind: "weth", wrap: true, amount: parseEther("0.02").toString() }] });
    assert.equal(over.value.ok, false);
    assert.match(over.value.reason, /^CapExceeded/);
    const notAllowed = await call(client, "mortise_simulate", { actions: [{ kind: "uniswapV3Swap", tokenIn: external.weth, tokenOut: USDG, fee: 100, amountIn: "1000", amountOutMinimum: "0" }] });
    assert.equal(notAllowed.value.ok, false);

    const bad = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1.5" }] });
    assert.equal(bad.isError, true);

    const done = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: parseEther("0.002").toString() }] });
    assert.equal(done.isError, false, done.text);
    assert.deepEqual(done.value.executed.map((e: { adapter: string }) => e.adapter), ["weth"]);
    const balances = await call(client, "mortise_balances", { tokens: [external.weth] });
    assert.equal(balances.value[1].balance, parseEther("0.002").toString());
    assert.equal(balances.value[1].decimals, 18);

    const t = await call(client, "mortise_trigger", { module: "dca" });
    assert.equal(t.isError, false, t.text);
    const early = await call(client, "mortise_trigger", { module: "dca" });
    assert.equal(early.isError, true);
    assert.match(early.text, /NotDue/);
    assert.equal(
      await f.client.readContract({ address: external.weth, abi: erc20Abi, functionName: "balanceOf", args: [vault] }),
      parseEther("0.0021"),
    );

    const v = await call(client, "mortise_vault");
    assert.equal(v.value.gate.installed, true);
    assert.equal(v.value.timelock.installed, false);
  } finally {
    await client.close();
  }
});

test("refuses a guardian's key, and the root key of a parent vault", async () => {
  const guardianKey = generatePrivateKey();
  const gv = await predictVault(f.client, singleKeyRoot(privateKeyToAccount(ownerKey).address), 12n);
  await f.wallets[0]!.sendTransaction({ to: gv, value: parseEther("0.02") });
  await ownerOp(gv, ownerKey, { kind: "execute", calls: [rootCalls.setGuardians([privateKeyToAccount(guardianKey).address], 1n, 7n * DAY)] }, 12n);
  const g = await startAndFail({ MORTISE_VAULT: gv, MORTISE_AGENT_KEY_FILE: keyFile("guardian.key", guardianKey, 0o600), MORTISE_RPC_URL: f.url });
  assert.notEqual(g.code, 0);
  assert.match(g.out, /guardian of the vault/);

  // A sub-vault of the main vault, created but never accepted into the Gate's family: the parent's root still
  // runs it through MortiseSubVaults, so its key must not serve as the child's agent key.
  await ownerOp(vault, ownerKey, subVaults.install());
  const child = await f.client.readContract({ address: mortise.subVaults, abi: subVaultsAbi, functionName: "predictSubVault", args: [vault, 1n] });
  await ownerOp(vault, ownerKey, { kind: "execute", calls: [subVaults.create(vault, 1n)] });
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "liveParent", args: [child] }), zeroAddress);
  const p = await startAndFail({ MORTISE_VAULT: child, MORTISE_AGENT_KEY_FILE: keyFile("parent.key", ownerKey, 0o600), MORTISE_RPC_URL: f.url });
  assert.notEqual(p.code, 0);
  assert.match(p.out, new RegExp(`root key of the parent vault ${vault}`, "i"));
});

test("refuses an empty RPC URL instead of falling back to another RPC", async () => {
  const r = await startAndFail({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent1.key", agentKey, 0o600), MORTISE_RPC_URL: "" });
  assert.notEqual(r.code, 0);
  assert.match(r.out, /http\(s\) URL/);
});

test("tool output never carries the RPC URL's key, also when the RPC fails mid-session", async () => {
  // A proxy in front of the fork, reached through a URL with a key in its path; it can be made to fail.
  let mode: "pass" | "fail" | "hang" = "pass";
  let dropBroadcast = false;
  const proxy: Server = createServer((req, res) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", async () => {
      if (mode === "hang") return;
      if (dropBroadcast && body.includes("eth_sendRawTransaction")) {
        res.writeHead(502).end("bad gateway");
        return;
      }
      if (mode === "fail") {
        res.writeHead(500).end("upstream down");
        return;
      }
      const r = await fetch(f.url, { method: "POST", headers: { "content-type": "application/json" }, body });
      res.writeHead(r.status, { "content-type": "application/json" }).end(await r.text());
    });
  });
  await new Promise<void>((ok) => proxy.listen(0, "127.0.0.1", ok));
  const port = (proxy.address() as { port: number }).port;
  // No /v2/ in the path: only the exact-URL redaction can hide this key.
  const url = `http://127.0.0.1:${port}/rpc/SECRETKEY0123456789`;
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent2.key", agentKey, 0o600), MORTISE_RPC_URL_FILE: keyFile("rpc2", url, 0o600) });
  try {
    const okCall = await call(client, "mortise_permissions");
    assert.equal(okCall.isError, false);
    mode = "fail";
    for (const [name, args] of [
      ["mortise_permissions", {}],
      ["mortise_simulate", { actions: [{ kind: "weth", wrap: true, amount: "1" }] }],
      ["mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1" }] }],
    ] as const) {
      const r = await call(client, name, args);
      assert.equal(r.isError, true, name);
      assert.doesNotMatch(r.text, /SECRETKEY/, name);
      assert.doesNotMatch(r.text, new RegExp(String(port)), name);
    }
    // An RPC that never answers: the tool still answers before the host's 60 s limit (the client would throw),
    // and says nothing went out, as the hang comes before the transaction is signed.
    mode = "hang";
    const started = Date.now();
    const hung = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1" }] });
    assert.equal(hung.isError, true);
    assert.ok(Date.now() - started < 60_000);
    assert.doesNotMatch(hung.text, /SECRETKEY/);

    // An RPC that serves everything but drops the broadcast: the answer is the signed hash, not an error.
    mode = "pass";
    dropBroadcast = true;
    const dropped = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1" }] });
    assert.equal(dropped.isError, false, dropped.text);
    assert.equal(dropped.value.status, "unknown");
    assert.match(dropped.value.transactionHash, /^0x[0-9a-f]{64}$/);
    assert.doesNotMatch(dropped.text, /SECRETKEY/);
  } finally {
    await client.close();
    proxy.close();
  }
});

test("liquidity inputs map to what the adapter reads; the price floor reads back", async () => {
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent3.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    // Decrease without amount0/amount1 and increase without liquidity are complete inputs.
    for (const a of [
      { kind: "uniswapV3Liquidity", op: "decrease", tokenId: "1", liquidity: "1", amount0Min: "0", amount1Min: "0" },
      { kind: "uniswapV3Liquidity", op: "increase", tokenId: "1", amount0: "1", amount1: "1", amount0Min: "0", amount1Min: "0" },
    ]) {
      const r = await call(client, "mortise_simulate", { actions: [a] });
      assert.equal(r.isError, false, r.text);
      assert.equal(r.value.ok, false);
      assert.doesNotMatch(r.value.reason, /needs/);
    }
    const missing = await call(client, "mortise_simulate", { actions: [{ kind: "uniswapV3Liquidity", op: "decrease", tokenId: "1", amount0Min: "0", amount1Min: "0" }] });
    assert.equal(missing.isError, true);
    assert.match(missing.text, /needs liquidity/);

    const floor = await call(client, "mortise_min_rate", { tokenIn: external.weth, tokenOut: USDG });
    assert.equal(floor.value.rate, rateOf(10n ** 18n, 10n ** 6n).toString());
  } finally {
    await client.close();
  }
});

test("a sent transaction that is not mined yet comes back as pending with its hash, not as a failure", async () => {
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent4.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    await f.test.setAutomine(false);
    const before = await f.client.readContract({ address: external.weth, abi: erc20Abi, functionName: "balanceOf", args: [vault] });
    const started = Date.now();
    const r = await call(client, "mortise_execute", { actions: [{ kind: "weth", wrap: true, amount: "1000" }] });
    assert.equal(r.isError, false, r.text);
    assert.equal(r.value.status, "pending");
    assert.ok(Date.now() - started < 60_000, "within the host's limit");
    await f.test.mine({ blocks: 1 });
    const receipt = await f.client.waitForTransactionReceipt({ hash: r.value.transactionHash });
    assert.equal(receipt.status, "success");
    assert.equal((await f.client.readContract({ address: external.weth, abi: erc20Abi, functionName: "balanceOf", args: [vault] })) - before, 1000n);
  } finally {
    await f.test.setAutomine(true);
    await client.close();
  }
});

test("a timeout while the transaction is being broadcast returns its signed hash, which is the one that lands", async () => {
  // Once armed, every request answers after 8 s: three requests come before signing (24 s), so the 30 s send
  // deadline falls while the broadcast is in flight.
  let armed = false;
  const proxy: Server = createServer((req, res) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", async () => {
      if (armed) await new Promise((r) => setTimeout(r, 8_000));
      const r = await fetch(f.url, { method: "POST", headers: { "content-type": "application/json" }, body });
      res.writeHead(r.status, { "content-type": "application/json" }).end(await r.text());
    });
  });
  await new Promise<void>((ok) => proxy.listen(0, "127.0.0.1", ok));
  const url = `http://127.0.0.1:${(proxy.address() as { port: number }).port}/`;
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent5.key", agentKey, 0o600), MORTISE_RPC_URL_FILE: keyFile("rpc5", url, 0o600) });
  try {
    const nonce = await f.client.getTransactionCount({ address: agent.address });
    armed = true;
    const started = Date.now();
    // Two writes at once, as a host may send them: the second waits behind the first, and once the first has
    // used up the send time it is refused without being started.
    const wrap = { actions: [{ kind: "weth", wrap: true, amount: "1000" }] };
    const [r, queued] = await Promise.all([call(client, "mortise_execute", wrap), call(client, "mortise_execute", wrap)]);
    assert.ok(Date.now() - started < 60_000, "within the host's limit");
    assert.equal(r.isError, false, r.text);
    assert.equal(r.value.status, "unknown");
    assert.equal(queued.isError, true, queued.text);
    assert.match(queued.text, /not started; nothing was sent/);
    const receipt = await f.client.waitForTransactionReceipt({ hash: r.value.transactionHash, timeout: 30_000 });
    assert.equal(receipt.status, "success");
    armed = false;
    await new Promise((ok) => setTimeout(ok, 15_000));
    assert.equal(await f.client.getTransactionCount({ address: agent.address }), nonce + 1);
  } finally {
    armed = false;
    await client.close();
    proxy.close();
  }
});

test("the added adapters map through mortise_simulate to the markets the SDK gives", async () => {
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent5.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    const cases: [Record<string, unknown>, Hex][] = [
      [{ kind: "uniswapV2Swap", tokenIn: ETH, tokenOut: USDG, amountIn: "10000000000000000", amountOutMinimum: "0" }, markets.uniswapV2Pair("0x8803c117ccae7B5146297876c2A25DF135141C4d")],
      [{ kind: "aaveV3", op: "supply", asset: USDG, amount: "1000000" }, markets.aaveV3(USDG)],
      [{ kind: "priors", op: "deposit", amount: "1000000", minShares: "0" }, markets.priorsLend()],
      [{ kind: "lighter", op: "deposit", amount: "1000000" }, markets.lighter()],
      [{ kind: "erc8004", op: "register", uri: "https://example.com/agent.json" }, markets.erc8004()],
    ];
    const r = await call(client, "mortise_simulate", { actions: cases.map(([a]) => a) });
    assert.equal(r.isError, false, r.text);
    assert.equal(r.value.ok, false, "the agent has no access to these adapters");
    assert.deepEqual(r.value.actions.map((a: { market: string }) => a.market), cases.map(([, m]) => m));
    const missing = await call(client, "mortise_simulate", { actions: [{ kind: "priors", op: "borrow", agentId: "1", amount: "1000000", maxFee: "1" }] });
    assert.equal(missing.isError, true);
    assert.match(missing.text, /needs term/);
  } finally {
    await client.close();
  }
});

test("mortise_pay_x402 pays a seller with the official facilitator through the escrow; reclaim names the escrow's refusal", async () => {
  const payee = f.accounts[6]!.address;
  const facilitatorWallet = f.wallets[5]!;
  const signer = { ...facilitatorWallet.extend(publicActions), address: facilitatorWallet.account.address } as unknown as Parameters<typeof toFacilitatorEvmSigner>[0];
  const facilitator = new ExactEvmScheme(toFacilitatorEvmSigner(signer));
  const accepted = { scheme: "exact", network: "eip155:4663", amount: "20000", asset: USDG, payTo: payee, maxTimeoutSeconds: 300, extra: { name: "Global Dollar", version: "1" } } as const;
  const resource = { url: "http://127.0.0.1/", description: "test", mimeType: "application/json" };
  const seller: Server = createServer(async (req, res) => {
    const header = req.headers["payment-signature"];
    if (!header) {
      res.writeHead(402, { "PAYMENT-REQUIRED": encodePaymentRequiredHeader({ x402Version: 2, error: "payment required", resource, accepts: [accepted] }) });
      return res.end("{}");
    }
    const payload = decodePaymentSignatureHeader(header as string);
    const verify = await facilitator.verify(payload, accepted);
    const settle = verify.isValid ? await facilitator.settle(payload, accepted) : undefined;
    res.writeHead(settle?.success ? 200 : 402, settle ? { "PAYMENT-RESPONSE": encodePaymentResponseHeader(settle) } : {});
    res.end(JSON.stringify({ hello: "paid" }));
  });
  await new Promise<void>((r) => seller.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${(seller.address() as { port: number }).port}/`;

  // USDG for the vault from the Morpho Blue singleton, and the agent's x402 access, cap and the listed payee.
  const holder: Address = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010";
  await f.test.impersonateAccount({ address: holder });
  await f.test.setBalance({ address: holder, value: parseEther("1") });
  const transfer = encodeFunctionData({ abi: erc20Abi, functionName: "transfer", args: [vault, 10n ** 6n] });
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: holder, to: USDG, data: transfer }) });
  await ownerOp(vault, ownerKey, { kind: "execute", calls: [gate.setAdapterAccess(agent.address, mortise.x402, true), gate.setCap(agent.address, USDG, 10n ** 6n, DAY)] });

  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent6.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    const unlisted = await call(client, "mortise_pay_x402", { url, maxValue: "100000" });
    assert.equal(unlisted.isError, true);
    assert.match(unlisted.text, /not listed.*nothing was sent/);
    const dear = await call(client, "mortise_pay_x402", { url, maxValue: "10000" });
    assert.match(dear.text, /above maxValue 10000; nothing was sent/);

    await ownerOp(vault, ownerKey, { kind: "execute", calls: [gate.setMarket(mortise.x402, markets.x402Payee(payee), true)] });
    const balance = () => f.client.readContract({ address: USDG, abi: erc20Abi, functionName: "balanceOf", args: [payee] });
    const before = await balance();
    const paid = await call(client, "mortise_pay_x402", { url, maxValue: "100000" });
    assert.equal(paid.isError, false, paid.text);
    assert.equal(paid.value.status, "confirmed");
    assert.deepEqual(paid.value.executed.map((e: { adapter: string }) => e.adapter), ["x402"]);
    assert.equal(paid.value.payment.status, 200, paid.text);
    assert.equal(paid.value.payment.collected, true);
    assert.equal((await balance()) - before, 20_000n);

    const refused = await call(client, "mortise_x402_reclaim", { nonce: paid.value.reclaim.nonce });
    assert.equal(refused.isError, true);
    assert.match(refused.text, /AlreadyPaid|StillOpen/);
  } finally {
    await client.close();
    seller.close();
  }
});

test("mortise_pay_x402 with a one-time key pays a seller that takes only a plain key, pays again from the same key, and refunds", async () => {
  const payee = privateKeyToAccount(generatePrivateKey()).address;
  const facilitatorWallet = f.wallets[5]!;
  const signer = { ...facilitatorWallet.extend(publicActions), address: facilitatorWallet.account.address } as unknown as Parameters<typeof toFacilitatorEvmSigner>[0];
  const facilitator = new ExactEvmScheme(toFacilitatorEvmSigner(signer));
  const accepted = { scheme: "exact", network: "eip155:4663", amount: "20000", asset: USDG, payTo: payee, maxTimeoutSeconds: 120, extra: { name: "Global Dollar", version: "1" } } as const;
  const resource = { url: "http://127.0.0.1/", description: "test", mimeType: "application/json" };
  // Answers 402 to every request while `collect` is false, as a seller that never settles, and to the next `refuse`
  // paid requests, as a seller whose node does not see the funding yet.
  let collect = true;
  let refuse = 0;
  let paidRequests = 0;
  const seller: Server = createServer(async (req, res) => {
    const header = req.headers["payment-signature"];
    if (header) paidRequests++;
    if (header && refuse > 0) {
      refuse--;
      res.writeHead(402);
      return res.end(JSON.stringify({ error: "invalid_exact_evm_insufficient_balance" }));
    }
    if (!header || !collect) {
      res.writeHead(402, { "PAYMENT-REQUIRED": encodePaymentRequiredHeader({ x402Version: 2, error: "payment required", resource, accepts: [accepted] }) });
      return res.end("{}");
    }
    const payload = decodePaymentSignatureHeader(header as string);
    const verify = await facilitator.verify(payload, accepted);
    const settle = verify.isValid ? await facilitator.settle(payload, accepted) : undefined;
    res.writeHead(settle?.success ? 200 : 402, settle ? { "PAYMENT-RESPONSE": encodePaymentResponseHeader(settle) } : {});
    res.end(JSON.stringify({ hello: "paid" }));
  });
  await new Promise<void>((r) => seller.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${(seller.address() as { port: number }).port}/`;

  const holder: Address = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010";
  await f.test.impersonateAccount({ address: holder });
  await f.test.setBalance({ address: holder, value: parseEther("1") });
  const transfer = encodeFunctionData({ abi: erc20Abi, functionName: "transfer", args: [vault, 10n ** 6n] });
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: holder, to: USDG, data: transfer }) });
  await ownerOp(vault, ownerKey, { kind: "execute", calls: [gate.setAdapterAccess(agent.address, mortise.x402Payer, true), gate.setCap(agent.address, USDG, 10n ** 6n, DAY)] });
  const usdg = (who: Address) => f.client.readContract({ address: USDG, abi: erc20Abi, functionName: "balanceOf", args: [who] });

  const keyDir = join(dir, "payers");
  const env = { MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent7.key", agentKey, 0o600), MORTISE_RPC_URL: f.url };
  const without = await connect(env);
  try {
    const refused = await call(without, "mortise_pay_x402", { url, maxValue: "100000", payer: "key" });
    assert.equal(refused.isError, true);
    assert.match(refused.text, /MORTISE_X402_KEY_DIR.*nothing was sent/);
  } finally {
    await without.close();
  }

  const client = await connect({ ...env, MORTISE_X402_KEY_DIR: keyDir });
  try {
    const unlisted = await call(client, "mortise_pay_x402", { url, maxValue: "100000", payer: "key" });
    assert.equal(unlisted.isError, true);
    assert.match(unlisted.text, /not listed.*nothing was sent/);
    assert.deepEqual(readdirSync(keyDir), [], "no key is kept for a payment that was never signed");

    await ownerOp(vault, ownerKey, { kind: "execute", calls: [gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(payee, 50_000n), true)] });
    const before = await usdg(payee);
    refuse = 1;
    const paid = await call(client, "mortise_pay_x402", { url, maxValue: "100000", payer: "key" });
    assert.equal(paid.isError, false, paid.text);
    assert.equal(paidRequests, 2, "refused once, then the same payment collected");
    assert.equal(paid.value.status, "confirmed");
    assert.deepEqual(paid.value.executed.map((e: { adapter: string }) => e.adapter), ["x402Payer"]);
    assert.equal(paid.value.payment.status, 200, paid.text);
    assert.equal(paid.value.payment.collected, true);
    assert.equal((await usdg(payee)) - before, 20_000n);
    const payer = paid.value.refund.payer as Address;
    assert.deepEqual(readdirSync(keyDir).sort(), [`${payer}.key`, `${payer}.last`]);
    assert.equal(statSync(join(keyDir, `${payer}.key`)).mode & 0o777, 0o600);
    assert.equal(statSync(join(keyDir, `${payer}.last`)).mode & 0o777, 0o600);
    assert.doesNotMatch(paid.text, new RegExp(readFileSync(join(keyDir, `${payer}.key`), "utf8").slice(2)), "the key never leaves its file");

    // The seller stops collecting: the same key pays, the payment stays with it, and the refund brings it back.
    collect = false;
    const held = await call(client, "mortise_pay_x402", { url, maxValue: "100000", payer: "key", payerAddress: payer });
    assert.equal(held.isError, false, held.text);
    assert.equal(held.value.refund.payer, payer);
    assert.equal(held.value.payment.collected, false);
    assert.equal(await usdg(payer), 20_000n);
    const busy = await call(client, "mortise_pay_x402", { url, maxValue: "100000", payer: "key", payerAddress: payer });
    assert.match(busy.text, /can still be collected.*nothing was sent/);
    assert.equal(existsSync(join(keyDir, `${payer}.busy`)), false, "a refused payment lets go of the key");
    const early = await call(client, "mortise_x402_refund", { payer });
    assert.equal(early.isError, true);
    assert.match(early.text, /can still be used.*nothing was sent/);

    await f.test.increaseTime({ seconds: 200 });
    await f.test.mine({ blocks: 1 });
    // A key held by another payment or refund, here or in another server sharing the directory, is refused.
    writeFileSync(join(keyDir, `${payer}.busy`), "");
    const held2 = await call(client, "mortise_x402_refund", { payer });
    assert.match(held2.text, /in use by another payment or refund.*nothing was sent/);
    const heldPay = await call(client, "mortise_pay_x402", { url, maxValue: "100000", payer: "key", payerAddress: payer });
    assert.match(heldPay.text, /in use by another payment or refund.*nothing was sent/);
    const listed = await call(client, "mortise_x402_keys");
    assert.equal(listed.value[0].busy, true);
    rmSync(join(keyDir, `${payer}.busy`));
    const vaultBefore = await usdg(vault);
    const refund = await call(client, "mortise_x402_refund", { payer });
    assert.equal(refund.isError, false, refund.text);
    assert.equal(refund.value.status, "confirmed");
    assert.equal(refund.value.refunded.value, "20000");
    assert.notEqual(JSON.parse(readFileSync(join(keyDir, `${payer}.last`), "utf8")).nonce, held.value.refund.nonce, "the refund is the key's last authorization now");
    assert.equal((await usdg(vault)) - vaultBefore, 20_000n);
    assert.equal((await call(client, "mortise_x402_refund", { payer })).value.status, "nothing to refund");
    const unknown = await call(client, "mortise_x402_refund", { payer: privateKeyToAccount(generatePrivateKey()).address });
    assert.match(unknown.text, /no payer key/);
    const keys = await call(client, "mortise_x402_keys");
    assert.equal(keys.isError, false, keys.text);
    assert.equal(keys.value.length, 1);
    assert.equal(keys.value[0].payer, payer);
    assert.equal(keys.value[0].balance, "0");
    assert.equal(keys.value[0].lastPayment.open, false, "the refund was collected");
    assert.equal(keys.value[0].busy, undefined);
  } finally {
    await client.close();
    seller.close();
  }
});

test("mortise_quantum_signal reads the Bellwether ladder and this vault's level", async () => {
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent8.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    const s = await call(client, "mortise_quantum_signal");
    assert.equal(s.isError, false, s.text);
    assert.ok(s.value.signal >= 0 && s.value.signal <= 3);
    assert.match(s.value.meaning, new RegExp(`^Level ${s.value.signal}:`));
    assert.equal(s.value.vault.address, vault);
    assert.equal(s.value.vault.level, 0);
  } finally {
    await client.close();
  }
});

test("an operator acts through its agent lease only while the owner renews it", async () => {
  const operatorKey = generatePrivateKey();
  const operator = privateKeyToAccount(operatorKey);
  await f.test.setBalance({ address: operator.address, value: parseEther("1") });
  const number = await nextLeaseNumber(f.client, vault, operator.address);
  const chain = await leaseChainFor(f.client, generateLeaseSecret(), { vault, operator: operator.address, number, step: 3600n, maxAhead: 3600n, kill: true });
  const { lease, calls } = await leaseSetup(f.client, chain, (await f.client.getBlock()).timestamp + DAY);
  await ownerOp(vault, ownerKey, {
    kind: "execute",
    calls: [...calls, gate.setAdapterAccess(lease, mortise.weth, true), gate.setCap(lease, ETH, parseEther("0.001"), DAY)],
  });
  const env = { MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("operator.key", operatorKey, 0o600), MORTISE_RPC_URL: f.url, MORTISE_LEASE: lease };

  // Another key than the lease's operator, and a contract the lease factory never made, are refused at start.
  const wrongKey = await startAndFail({ ...env, MORTISE_AGENT_KEY_FILE: keyFile("agent-l.key", agentKey, 0o600) });
  assert.notEqual(wrongKey.code, 0);
  assert.match(wrongKey.out, /not the lease's operator/);
  const notLease = await startAndFail({ ...env, MORTISE_LEASE: vault });
  assert.notEqual(notLease.code, 0);
  assert.match(notLease.out, /not created by a Mortise lease factory/);
  // A mixed-case address with a wrong checksum is named as such, not as a wrong lease.
  const at = [...lease].findIndex((ch, i) => i > 1 && /[a-fA-F]/.test(ch));
  const flipped = lease.slice(0, at) + (lease[at] === lease[at]!.toLowerCase() ? lease[at]!.toUpperCase() : lease[at]!.toLowerCase()) + lease.slice(at + 1);
  const badSum = await startAndFail({ ...env, MORTISE_LEASE: flipped });
  assert.notEqual(badSum.code, 0);
  assert.match(badSum.out, /EIP-55 checksum/);

  const client = await connect(env);
  try {
    assert.ok((await client.listTools()).tools.some((t) => t.name === "mortise_lease"));
    const before = await call(client, "mortise_lease");
    assert.equal(before.value.version, 2);
    assert.equal(before.value.namedByGate, true);
    assert.equal(before.value.canAct, false);
    const wrap = { actions: [{ kind: "weth", wrap: true, amount: parseEther("0.0001").toString() }] };
    // Named in the Gate, but never renewed: the lease refuses before the Gate is asked.
    const early = await call(client, "mortise_execute", wrap);
    assert.equal(early.isError, true);
    assert.match(early.text, /LeaseExpired/);

    await renewLease(f.client, f.wallets[0]!, lease, await leaseLinks(f.client, lease, chain, 1));
    const p = await call(client, "mortise_permissions", { tokens: [] });
    assert.equal(p.value.agent, lease);
    assert.equal(p.value.live, true);
    const sim = await call(client, "mortise_simulate", wrap);
    assert.equal(sim.value.ok, true, sim.text);
    const done = await call(client, "mortise_execute", wrap);
    assert.equal(done.isError, false, done.text);
    assert.deepEqual(done.value.executed.map((e: { adapter: string }) => e.adapter), ["weth"]);
    const over = await call(client, "mortise_simulate", { actions: [{ kind: "weth", wrap: true, amount: parseEther("0.01").toString() }] });
    assert.match(over.value.reason, /^CapExceeded/);
    const v = await call(client, "mortise_vault");
    assert.deepEqual(v.value.agent, { kind: "lease", address: lease, operator: operator.address });

    // The owner sends nothing more; an hour later the lease stops the operator by itself.
    await f.test.increaseTime({ seconds: 3601 });
    await f.test.mine({ blocks: 1 });
    const after = await call(client, "mortise_lease");
    assert.equal(after.value.live, false);
    assert.equal(after.value.namedByGate, true);
    const late = await call(client, "mortise_execute", wrap);
    assert.equal(late.isError, true);
    assert.match(late.text, /LeaseExpired/);
  } finally {
    await client.close();
  }
});

test("an agent runs a call adapter's listed functions by signature, and nothing the list or the vault does not allow", async () => {
  const WETH = external.weth;
  const specs = [
    callSpec({ target: WETH, signature: "deposit()", maxValue: parseEther("0.001"), minInterval: 3600 }),
    callSpec({ target: WETH, signature: "withdraw(uint256)", rules: [{ arg: 0, check: "AtMost", value: parseEther("0.0001") }] }),
    callSpec({ target: WETH, signature: "deposit()", maxValue: parseEther("0.001") }),
  ];
  const adapter = await predictCallAdapter(f.client, specs, [WETH]);
  await ownerOp(vault, ownerKey, {
    kind: "execute",
    calls: [createCallAdapter(specs, [WETH]), ...callAdapterSetup({ actor: agent.address, adapter, specs, enable: [0, 1], caps: [{ token: WETH, limit: parseEther("0.001"), period: DAY }] })],
  });
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent-call.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    const p = await call(client, "mortise_permissions", { tokens: [WETH] });
    assert.equal(p.isError, false, p.text);
    assert.ok(p.value.adapters.some((a: { name?: string; adapter: string }) => a.name === "call" && a.adapter === adapter), p.text);
    const list = await call(client, "mortise_call_adapters");
    assert.equal(list.isError, false, list.text);
    assert.equal(list.value.length, 1);
    assert.equal(list.value[0].adapter, adapter);
    assert.deepEqual(list.value[0].watchedTokens, [WETH]);
    assert.deepEqual(
      list.value[0].functions.map((x: { index: number; enabled: boolean; words: number; readyAt: string }) => [x.index, x.enabled, x.words, x.readyAt]),
      [[0, true, 0, "0"], [1, true, 1, "0"], [2, false, 0, "0"]],
    );
    assert.deepEqual(list.value[0].functions[1].rules, [{ word: 0, check: "AtMost", value: "0x" + parseEther("0.0001").toString(16).padStart(64, "0") }]);

    const deposit = { kind: "call", adapter, steps: [{ spec: 0, value: parseEther("0.0001").toString(), signature: "deposit()", values: [] }] };
    const sim = await call(client, "mortise_simulate", { actions: [deposit] });
    assert.equal(sim.value.ok, true, sim.text);
    assert.equal(sim.value.actions[0].adapter, adapter);
    // Words meant for another function never reach the adapter, and a step names a function the adapter lists.
    const wrongFn = await call(client, "mortise_execute", { actions: [{ kind: "call", adapter, steps: [{ spec: 1, signature: "approve(address,uint256)", values: [vault, "1"] }] }] });
    assert.equal(wrongFn.isError, true);
    assert.match(wrongFn.text, /not approve\(address,uint256\).*nothing was sent/);
    const noFn = await call(client, "mortise_simulate", { actions: [{ kind: "call", adapter, steps: [{ spec: 7, args: "0x" }] }] });
    assert.equal(noFn.isError, true);
    assert.match(noFn.text, /lists 3 functions; there is no function 7/);
    const notAdapter = await call(client, "mortise_simulate", { actions: [{ kind: "call", adapter: mortise.weth, steps: [{ spec: 0, args: "0x" }] }] });
    assert.equal(notAdapter.isError, true);
    assert.match(notAdapter.text, /not created by a Mortise call adapter factory/);
    const both = await call(client, "mortise_simulate", { actions: [{ kind: "call", adapter, steps: [{ spec: 1, signature: "withdraw(uint256)", values: ["1"], args: "0x" }] }] });
    assert.equal(both.isError, true);
    assert.match(both.text, /give signature and values, or args, not both/);

    // The adapter and the vault refuse what their limits do not allow.
    const over = await call(client, "mortise_simulate", { actions: [{ kind: "call", adapter, steps: [{ spec: 1, signature: "withdraw(uint256)", values: [(parseEther("0.0001") + 1n).toString()] }] }] });
    assert.match(over.value.reason, /^ArgNotAllowed/);
    const off = await call(client, "mortise_simulate", { actions: [{ kind: "call", adapter, steps: [{ spec: 2, value: "1", signature: "deposit()", values: [] }] }] });
    assert.match(off.value.reason, /^NotEnabled/);

    const done = await call(client, "mortise_execute", { actions: [deposit] });
    assert.equal(done.isError, false, done.text);
    assert.deepEqual(done.value.executed.map((e: { adapter: string }) => e.adapter), [adapter]);
    const wethBefore = await f.client.readContract({ address: WETH, abi: erc20Abi, functionName: "balanceOf", args: [vault] });
    const out = await call(client, "mortise_execute", { actions: [{ kind: "call", adapter, steps: [{ spec: 1, signature: "withdraw(uint256)", values: [parseEther("0.0001").toString()] }] }] });
    assert.equal(out.isError, false, out.text);
    assert.equal(await f.client.readContract({ address: WETH, abi: erc20Abi, functionName: "balanceOf", args: [vault] }), wethBefore - parseEther("0.0001"));
    const again = await call(client, "mortise_simulate", { actions: [deposit] });
    assert.match(again.value.reason, /^TooSoon/);
    const later = await call(client, "mortise_call_adapters");
    assert.ok(BigInt(later.value[0].functions[0].readyAt) > 0n);
  } finally {
    await client.close();
  }
});

test("mortise_creator_fees gives the claim steps for a Pons v3 launch whose fees go to the vault, and they run as given", async () => {
  // A live launch quoted in ETH, its fees moved to the vault from the recipient on record, and one credit as the hook makes it.
  const token: Address = "0xfb31B2345387AaeF9eC2Bb8D7f25827A02b643DA";
  const client = await connect({ MORTISE_VAULT: vault, MORTISE_AGENT_KEY_FILE: keyFile("agent-pons.key", agentKey, 0o600), MORTISE_RPC_URL: f.url });
  try {
    const launch = await ponsLaunch(f.client, token);
    const specs = ponsClaimSpecs(launch);
    const adapter = await predictCallAdapter(f.client, specs);
    const first = await call(client, "mortise_creator_fees", { token });
    assert.equal(first.isError, false, first.text);
    assert.equal(first.value.recipientIsVault, false);
    assert.deepEqual(first.value.credits.map((x: { amount: string }) => x.amount), ["0", "0"]);
    assert.deepEqual(first.value.steps, []);
    assert.equal(first.value.adapter, adapter);
    assert.equal(first.value.agentMayUseAdapter, false);

    const asFrom = async (from: Address, to: Address, data: Hex, value = 0n) => {
      await f.test.impersonateAccount({ address: from });
      await f.test.setBalance({ address: from, value: (await f.client.getBalance({ address: from })) + parseEther("2") });
      const hash = await f.test.sendUnsignedTransaction({ from, to, data, value });
      assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");
      await f.test.stopImpersonatingAccount({ address: from });
    };
    await asFrom(launch.recipient, ponsV3.factory, ponsMoveFees(token, vault).data!);
    const credit = encodeFunctionData({ abi: [{ type: "function", name: "credit", inputs: [{ type: "address", name: "recipient" }], outputs: [], stateMutability: "payable" }], functionName: "credit", args: [vault] });
    await asFrom(launch.hook, ponsV3.feeEscrow, credit, parseEther("0.002"));
    await ownerOp(vault, ownerKey, { kind: "execute", calls: [createCallAdapter(specs), ...callAdapterSetup({ actor: agent.address, adapter, specs, enable: [0, 1] })] });

    const ready = await call(client, "mortise_creator_fees", { token });
    assert.equal(ready.value.recipientIsVault, true);
    assert.equal(ready.value.agentMayUseAdapter, true);
    assert.deepEqual(ready.value.credits.map((c: { amount: string }) => c.amount), [parseEther("0.002").toString(), "0"]);
    assert.deepEqual(ready.value.steps, [{ spec: 0, signature: "claim()", values: [] }]);
    assert.deepEqual(ready.value.notEnabled, []);
    const before = await f.client.getBalance({ address: vault });
    const done = await call(client, "mortise_execute", { actions: [{ kind: "call", adapter, steps: ready.value.steps }] });
    assert.equal(done.isError, false, done.text);
    assert.equal(await f.client.readContract({ address: ponsV3.feeEscrow, abi: ponsFeeEscrowAbi, functionName: "balanceOf", args: [vault] }), 0n);
    assert.equal(await f.client.getBalance({ address: vault }), before + parseEther("0.002"), "the claim paid the vault its whole credit");
    const empty = await call(client, "mortise_creator_fees", { token });
    assert.deepEqual(empty.value.steps, []);

    // The owner sets up a split to two sub-vaults with a 0.003 ETH daily cap; the agent claims and splits in one call.
    // A new period starts a fresh window: earlier tests spent from the agent's one-day ETH cap.
    const setup = await ponsSplitSetup(f.client, { vault, actor: agent.address, launch, create: 2, caps: [{ asset: zeroAddress, limit: parseEther("0.003") }], period: 2n * DAY });
    await ownerOp(vault, ownerKey, { kind: "execute", calls: setup.calls });
    const split = [
      { to: setup.children[0]!, bps: 7000 },
      { to: setup.children[1]!, bps: 3000 },
    ];
    assert.deepEqual((await call(client, "mortise_creator_fees", { token, split })).value.splitActions, []);
    await asFrom(launch.hook, ponsV3.feeEscrow, credit, parseEther("0.004"));
    const plan = await call(client, "mortise_creator_fees", { token, split });
    assert.equal(plan.isError, false, plan.text);
    assert.deepEqual(plan.value.splitActions, [
      { kind: "call", adapter, steps: [{ spec: 0, signature: "claim()", values: [] }] },
      { kind: "familyTransfer", token: zeroAddress, to: setup.children[0], amount: parseEther("0.0021").toString() },
      { kind: "familyTransfer", token: zeroAddress, to: setup.children[1], amount: parseEther("0.0009").toString() },
    ]);
    const vaultBefore = await f.client.getBalance({ address: vault });
    const ran = await call(client, "mortise_execute", { actions: plan.value.splitActions });
    assert.equal(ran.isError, false, ran.text);
    assert.equal(await f.client.getBalance({ address: setup.children[0]! }), parseEther("0.0021"));
    assert.equal(await f.client.getBalance({ address: setup.children[1]! }), parseEther("0.0009"));
    assert.equal(await f.client.getBalance({ address: vault }), vaultBefore + parseEther("0.001"), "the part over the cap stays in the vault");
    // The window is used up: the next claim moves nothing. A move outside the family is refused by the family adapter.
    await asFrom(launch.hook, ponsV3.feeEscrow, credit, parseEther("0.001"));
    const full = await call(client, "mortise_creator_fees", { token, split });
    assert.deepEqual(full.value.splitActions, [{ kind: "call", adapter, steps: [{ spec: 0, signature: "claim()", values: [] }] }]);
    const refused = await call(client, "mortise_simulate", { actions: [{ kind: "familyTransfer", token: zeroAddress, to: agent.address, amount: "1" }] });
    assert.match(refused.value.reason, /^NotFamily/);
    const outsider = await call(client, "mortise_creator_fees", { token, split: [{ to: agent.address, bps: 10000 }] });
    assert.equal(outsider.isError, true);
    assert.match(outsider.text, /not a linked sub-vault/);
  } finally {
    await client.close();
  }
});
