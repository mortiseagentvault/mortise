// x402 to a seller that collects only once the work is verified, as Idlex (idlex.network) does, against the live
// contracts on a mainnet fork. The seller answers in Idlex's v1 format with its real payee, price and terms
// (minValidSeconds 7200, maxTimeoutSeconds 10800), takes the payment with a 200 and "pending", and collects it with
// the official @x402/evm facilitator hours later. Both payers are covered: a one-time key and the escrow. A job that
// is never verified leaves the payment uncollected, and it goes back to the vault after its validBefore.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { after, before, test } from "node:test";
import { ExactEvmScheme } from "@x402/evm/exact/facilitator";
import { toFacilitatorEvmSigner } from "@x402/evm";
import { encodeFunctionData, parseEther, publicActions, type Address } from "viem";
import { generatePrivateKey } from "viem/accounts";
import {
  buildRootOp,
  createVault,
  ecdsaRootSigner,
  gate,
  markets,
  mortise,
  payX402,
  payX402WithKey,
  sendUserOpDirect,
  singleKeyRoot,
  x402Collected,
  x402Escrow,
  x402PayerState,
  x402Refund,
  type Root,
  type RootCall,
  type RootKeySigner,
  type X402PayerLast,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
// Idlex's Holder Vault, the payTo of every Idlex job (GET https://www.idlex.network/api/network/x402).
const IDLEX_PAY_TO: Address = "0x7EF6C1C8e60E93dBb7332572FA912d32Ef551c8c";
// The Morpho Blue singleton holds plenty of USDG.
const USDG_HOLDER: Address = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010";
const DAY = 86_400n;
const PRICE = 500n;
const MIN_VALID = 7_200n;
const TIMEOUT = 10_800n;
// When the job is verified and the seller collects: 2 hours 50 minutes after the payment.
const VERIFIED_AFTER = 10_200;

const balanceOf = (who: Address) =>
  ({ address: USDG, abi: [{ type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" }], functionName: "balanceOf", args: [who] }) as const;

let f: Awaited<ReturnType<typeof startFork>>;
let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;

const now = async () => (await f.client.getBlock()).timestamp;
const send = async (call: RootCall) => sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner] }));
const warp = async (seconds: number) => {
  await f.test.increaseTime({ seconds });
  await f.test.mine({ blocks: 1 });
};

before(async () => {
  f = await startFork();
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 43n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.05") });
  await f.test.impersonateAccount({ address: USDG_HOLDER });
  await f.test.setBalance({ address: USDG_HOLDER, value: parseEther("1") });
  const data = encodeFunctionData({ abi: [{ type: "function", name: "transfer", inputs: [{ type: "address" }, { type: "uint256" }], outputs: [{ type: "bool" }], stateMutability: "nonpayable" }], functionName: "transfer", args: [vault, 10n ** 6n] });
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: USDG_HOLDER, to: USDG, data }) });
  const agent = f.accounts[2]!.address;
  // The owner lists Idlex for both payers: the escrow by payee, the one-time key by payee and limit per payment.
  const setup: RootCall = {
    kind: "execute",
    calls: [
      gate.setAgent(agent, (await now()) + 2n * DAY),
      gate.setAdapterAccess(agent, mortise.x402, true),
      gate.setAdapterAccess(agent, mortise.x402Payer, true),
      gate.setCap(agent, USDG, 100_000n, DAY),
      gate.setMarket(mortise.x402, markets.x402Payee(IDLEX_PAY_TO), true),
      gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(IDLEX_PAY_TO, 10_000n), true),
    ],
  };
  assert.equal((await send(setup)).success, true);
});
after(() => f?.stop());

/**
 * A seller in Idlex's format: a v1 402 body with Idlex's terms, and for a paid request a 200 with the job pending,
 * once the official facilitator verifies the payment and the payment stays valid at least minValidSeconds by the
 * fork's clock. `collect` settles the payments taken so far, as Idlex does once each job is verified. The facilitator
 * reads this machine's clock, which the warps leave behind: the deadline that binds is the chain's, in USDG and in the
 * escrow.
 */
async function idlexLikeSeller() {
  const facilitatorWallet = f.wallets[5]!;
  const signer = { ...facilitatorWallet.extend(publicActions), address: facilitatorWallet.account.address } as unknown as Parameters<typeof toFacilitatorEvmSigner>[0];
  const facilitator = new ExactEvmScheme(toFacilitatorEvmSigner(signer));
  const resource = "https://www.idlex.network/api/network/x402/jobs";
  const requirement = {
    scheme: "exact",
    network: "eip155:4663",
    maxAmountRequired: PRICE.toString(),
    resource,
    description: "Idlex text job, cheapest (0.0005 USDG), charged only once verified",
    mimeType: "application/json",
    payTo: IDLEX_PAY_TO,
    maxTimeoutSeconds: Number(TIMEOUT),
    asset: USDG,
    extra: { name: "Global Dollar", version: "1", chainId: 4663, minValidSeconds: Number(MIN_VALID), prefer: "cheapest", listed: PRICE.toString() },
  };
  // The same terms in the facilitator's v2 shape.
  const accepted = { scheme: "exact", network: "eip155:4663", amount: PRICE.toString(), asset: USDG, payTo: IDLEX_PAY_TO, maxTimeoutSeconds: Number(TIMEOUT), extra: { name: "Global Dollar", version: "1" } } as const;
  const pending: { jobId: string; payload: Parameters<typeof facilitator.settle>[0] }[] = [];
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const header = req.headers["x-payment"];
    if (!header) {
      res.writeHead(402, { "content-type": "application/json" });
      return res.end(JSON.stringify({ x402Version: 1, error: "X-PAYMENT header is required", accepts: [requirement] }));
    }
    const v1 = JSON.parse(Buffer.from(header as string, "base64").toString("utf8")) as { x402Version: number; scheme: string; network: string; payload: { authorization: { validBefore: string } } };
    // The seller's clock is the fork's, which the tests move forward hours at a time.
    const sellerNow = await now();
    if (v1.x402Version !== 1 || v1.scheme !== "exact" || v1.network !== "eip155:4663" || BigInt(v1.payload.authorization.validBefore) - sellerNow < MIN_VALID) {
      res.writeHead(402, { "content-type": "application/json" });
      return res.end(JSON.stringify({ x402Version: 1, error: "payment must stay valid minValidSeconds", accepts: [requirement] }));
    }
    const payload = { x402Version: 2, payload: v1.payload, resource: { url: resource, description: requirement.description, mimeType: "application/json" }, accepted } as unknown as Parameters<typeof facilitator.settle>[0];
    const verify = await facilitator.verify(payload, accepted);
    if (!verify.isValid) {
      res.writeHead(402, { "content-type": "application/json" });
      return res.end(JSON.stringify({ x402Version: 1, error: verify.invalidReason, accepts: [requirement] }));
    }
    const jobId = `0x${(pending.length + 1).toString(16).padStart(64, "0")}`;
    pending.push({ jobId, payload });
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ jobId, payment: { state: "pending" }, spec: JSON.parse(body || "{}").spec }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const collect = async () => {
    const results = [];
    for (const p of pending.splice(0)) {
      try {
        results.push((await facilitator.settle(p.payload, accepted)).success);
      } catch {
        results.push(false);
      }
    }
    return results;
  };
  return { url: `http://127.0.0.1:${(server.address() as { port: number }).port}/api/network/x402/jobs`, collect, close: () => server.close() };
}

const job = { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ spec: { kind: "text", params: { model: "qwen2.5-3b", maxTokens: 32, prompt: "Say hi." } }, prefer: "cheapest" }) };

test("a one-time key pays Idlex's terms, and Idlex collects once the job is verified, hours later", async () => {
  const s = await idlexLikeSeller();
  try {
    const payerKey = generatePrivateKey();
    let record: X402PayerLast | null = null;
    const holderBefore = await f.client.readContract(balanceOf(IDLEX_PAY_TO));
    const vaultBefore = await f.client.readContract(balanceOf(vault));
    const chainNow = await now();
    const paid = await payX402WithKey(f.client, f.wallets[2]!, vault, s.url, {
      init: job,
      maxValue: 1_000n,
      payerKey,
      last: record,
      onSigned: (l) => {
        record = l;
      },
    });
    assert.equal(paid.status, 200, paid.body);
    assert.equal(JSON.parse(paid.body).payment.state, "pending");
    assert.equal(paid.collected, false, "not collected before the job is verified");
    assert.ok(paid.payment.validBefore - chainNow >= TIMEOUT, "valid for the seller's timeout");
    assert.ok(paid.payment.validBefore - chainNow <= DAY, "within the day the contracts accept");
    assert.equal(paid.payment.to, IDLEX_PAY_TO);
    assert.equal((await x402PayerState(f.client, paid.payment.payer)).balance, PRICE, "the key holds exactly the price");
    assert.equal(vaultBefore - (await f.client.readContract(balanceOf(vault))), PRICE);

    await warp(VERIFIED_AFTER);
    assert.deepEqual(await s.collect(), [true]);
    assert.equal((await f.client.readContract(balanceOf(IDLEX_PAY_TO))) - holderBefore, PRICE, "Idlex's Holder Vault got the price");
    const state = await x402PayerState(f.client, paid.payment.payer, paid.payment.nonce);
    assert.deepEqual(state, { balance: 0n, used: true });
    assert.equal(await x402Refund(f.client, f.wallets[3]!, vault, payerKey, record, (l) => {
        record = l;
      }), undefined, "nothing left to refund");
  } finally {
    s.close();
  }
});

test("the escrow pays Idlex's terms, and Idlex collects once the job is verified, hours later", async () => {
  const s = await idlexLikeSeller();
  try {
    const holderBefore = await f.client.readContract(balanceOf(IDLEX_PAY_TO));
    const chainNow = await now();
    const paid = await payX402(f.client, f.wallets[2]!, vault, s.url, { init: job, maxValue: 1_000n });
    assert.equal(paid.status, 200, paid.body);
    assert.equal(paid.collected, false);
    assert.ok(paid.terms.validBefore - chainNow >= TIMEOUT);
    assert.ok(paid.terms.validBefore - chainNow <= DAY);

    await warp(VERIFIED_AFTER);
    assert.deepEqual(await s.collect(), [true]);
    assert.equal((await f.client.readContract(balanceOf(IDLEX_PAY_TO))) - holderBefore, PRICE);
    assert.equal(await x402Collected(f.client, paid.terms.nonce), true);
  } finally {
    s.close();
  }
});

test("a job never verified leaves the payment uncollected, and it goes back to the vault after validBefore", async () => {
  const s = await idlexLikeSeller();
  try {
    const payerKey = generatePrivateKey();
    let record: X402PayerLast | null = null;
    const keep = (l: X402PayerLast) => {
      record = l;
    };
    const holderBefore = await f.client.readContract(balanceOf(IDLEX_PAY_TO));
    const vaultBefore = await f.client.readContract(balanceOf(vault));
    const byKey = await payX402WithKey(f.client, f.wallets[2]!, vault, s.url, { init: job, maxValue: 1_000n, payerKey, last: record, onSigned: keep });
    const byEscrow = await payX402(f.client, f.wallets[2]!, vault, s.url, { init: job, maxValue: 1_000n });
    assert.equal(byKey.status, 200, byKey.body);
    assert.equal(byEscrow.status, 200, byEscrow.body);
    assert.equal(vaultBefore - (await f.client.readContract(balanceOf(vault))), 2n * PRICE);

    // Before validBefore neither comes back: the seller may still collect.
    await assert.rejects(x402Refund(f.client, f.wallets[3]!, vault, payerKey, record, keep), /can still be collected/);
    const early = x402Escrow.reclaim(byEscrow.terms.nonce);
    await assert.rejects(f.client.call({ account: f.accounts[3]!.address, to: early.to, data: early.data }));

    await warp(Number(TIMEOUT) + 60);
    assert.deepEqual(await s.collect(), [false, false], "too late to collect");
    assert.equal(await f.client.readContract(balanceOf(IDLEX_PAY_TO)), holderBefore);
    assert.equal((await x402Refund(f.client, f.wallets[3]!, vault, payerKey, record, keep))?.value, PRICE);
    const r = x402Escrow.reclaim(byEscrow.terms.nonce);
    assert.equal((await f.client.waitForTransactionReceipt({ hash: await f.wallets[3]!.sendTransaction({ to: r.to, data: r.data }) })).status, "success");
    assert.equal(await f.client.readContract(balanceOf(vault)), vaultBefore, "both payments are back in the vault");
  } finally {
    s.close();
  }
});

