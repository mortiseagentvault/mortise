// The one-time payer mode of x402 and the Bellwether signal, against the live contracts on a mainnet fork: a seller
// whose facilitator is the official @x402/evm one collects from the key the vault funded, the SDK lists the payees
// the owner set with their limits, an uncollected payment comes back, and the signal reads match the ladder.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { after, before, test } from "node:test";
import { encodePaymentRequiredHeader, decodePaymentSignatureHeader, encodePaymentResponseHeader } from "@x402/core/http";
import { ExactEvmScheme } from "@x402/evm/exact/facilitator";
import { toFacilitatorEvmSigner } from "@x402/evm";
import { encodeFunctionData, parseEther, publicActions, type Address } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  actions,
  buildRootOp,
  createVault,
  ecdsaRootSigner,
  gate,
  gateAbi,
  markets,
  mortise,
  mortiseErrorName,
  payX402WithKey,
  planAction,
  prepareX402Payer,
  quantumSignal,
  signUsdgAuthorization,
  sendUserOpDirect,
  singleKeyRoot,
  x402PayerAbi,
  x402PayerLimits,
  x402PayerState,
  x402Refund,
  type Root,
  type RootCall,
  type X402PayerLast,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
// The Morpho Blue singleton holds plenty of USDG.
const USDG_HOLDER: Address = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010";
const DAY = 86_400n;
const PRICE = 20_000n;
const LIMIT = 50_000n;

const balanceOf = (who: Address) =>
  ({ address: USDG, abi: [{ type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" }], functionName: "balanceOf", args: [who] }) as const;

let f: Awaited<ReturnType<typeof startFork>>;
let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;

const now = async () => (await f.client.getBlock()).timestamp;
const send = async (call: RootCall) => sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner] }));

before(async () => {
  f = await startFork();
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 41n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.05") });
  await f.test.impersonateAccount({ address: USDG_HOLDER });
  await f.test.setBalance({ address: USDG_HOLDER, value: parseEther("1") });
  const data = encodeFunctionData({ abi: [{ type: "function", name: "transfer", inputs: [{ type: "address" }, { type: "uint256" }], outputs: [{ type: "bool" }], stateMutability: "nonpayable" }], functionName: "transfer", args: [vault, 10n ** 6n] });
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: USDG_HOLDER, to: USDG, data }) });
  const agent = f.accounts[2]!.address;
  const setup: RootCall = {
    kind: "execute",
    calls: [gate.setAgent(agent, (await now()) + DAY), gate.setAdapterAccess(agent, mortise.x402Payer, true), gate.setCap(agent, USDG, 200_000n, DAY)],
  };
  assert.equal((await send(setup)).success, true);
});
after(() => f?.stop());

/** A seller on this machine whose facilitator is the official @x402/evm one, settling on the fork. */
async function seller(payTo: Address) {
  const facilitatorWallet = f.wallets[5]!;
  const signer = { ...facilitatorWallet.extend(publicActions), address: facilitatorWallet.account.address } as unknown as Parameters<typeof toFacilitatorEvmSigner>[0];
  const facilitator = new ExactEvmScheme(toFacilitatorEvmSigner(signer));
  const accepted = { scheme: "exact", network: "eip155:4663", amount: PRICE.toString(), asset: USDG, payTo, maxTimeoutSeconds: 120, extra: { name: "Global Dollar", version: "1" } } as const;
  const resource = { url: "http://127.0.0.1/", description: "test", mimeType: "application/json" };
  // Paid requests to answer 402 before verifying, as a facilitator whose node does not see the funding yet.
  const state = { refuse: 0, paidRequests: 0 };
  const server = createServer(async (req, res) => {
    const header = req.headers["payment-signature"];
    if (!header) {
      res.writeHead(402, { "PAYMENT-REQUIRED": encodePaymentRequiredHeader({ x402Version: 2, error: "payment required", resource, accepts: [accepted] }) });
      return res.end("{}");
    }
    state.paidRequests++;
    if (state.refuse > 0) {
      state.refuse--;
      res.writeHead(402);
      return res.end(JSON.stringify({ error: "invalid_exact_evm_insufficient_balance" }));
    }
    const payload = decodePaymentSignatureHeader(header as string);
    const verify = await facilitator.verify(payload, accepted);
    const settle = verify.isValid ? await facilitator.settle(payload, accepted) : undefined;
    res.writeHead(settle?.success ? 200 : 402, settle ? { "PAYMENT-RESPONSE": encodePaymentResponseHeader(settle) } : {});
    res.end(JSON.stringify({ verify }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  return { url: `http://127.0.0.1:${(server.address() as { port: number }).port}/`, state, close: () => server.close() };
}

test("the payee and limit market matches the adapter's", async () => {
  const payee = f.accounts[6]!.address;
  const onChain = await f.client.readContract({ address: mortise.x402Payer, abi: x402PayerAbi, functionName: "marketOf", args: [payee, LIMIT] });
  assert.equal(onChain, markets.x402PayerLimit(payee, LIMIT));
  assert.throws(() => markets.x402PayerLimit(payee, 1n << 96n), /96 bits/);
});

test("payX402WithKey pays a seller that takes only a plain key, from a key the vault funds with the price", async () => {
  const payee = f.accounts[6]!.address;
  const s = await seller(payee);
  try {
    const payerKey = generatePrivateKey();
    // The key's record, as the caller keeps it: replaced before every funding.
    let record: X402PayerLast | null = null;
    const pay = () =>
      payX402WithKey(f.client, f.wallets[2]!, vault, s.url, {
        maxValue: 100_000n,
        payerKey,
        last: record,
        onSigned: (l) => {
          record = l;
        },
      });
    await assert.rejects(pay(), /is not listed/);
    // A limit below the price does not cover it.
    assert.equal((await send({ kind: "execute", calls: [gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(payee, PRICE - 1n), true)] })).success, true);
    await assert.rejects(pay(), /is not listed/);
    assert.equal(record, null, "nothing signed, nothing recorded");
    assert.equal((await send({ kind: "execute", calls: [gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(payee, LIMIT), true)] })).success, true);
    const limits = await x402PayerLimits(f.client, vault);
    assert.deepEqual(
      limits.map((l) => [l.payee, l.limit]).sort((a, b) => (a[1]! < b[1]! ? -1 : 1)),
      [
        [payee, PRICE - 1n],
        [payee, LIMIT],
      ],
    );

    const sellerBefore = await f.client.readContract(balanceOf(payee));
    const vaultBefore = await f.client.readContract(balanceOf(vault));
    const paid = await pay();
    assert.equal(paid.status, 200, paid.body);
    assert.equal(paid.collected, true);
    assert.equal(paid.settlement?.success, true);
    assert.deepEqual(record, paid.last, "the record was handed over before the funding");
    assert.equal(JSON.stringify(paid, (_, v) => (typeof v === "bigint" ? v.toString() : v)).includes(payerKey.slice(2)), false, "the key is not in the result");
    assert.equal(paid.payment.limit, LIMIT, "the smallest listed limit that covers the price");
    assert.equal((await f.client.readContract(balanceOf(payee))) - sellerBefore, PRICE, "the seller got the price");
    assert.equal(vaultBefore - (await f.client.readContract(balanceOf(vault))), PRICE, "the vault paid exactly the price");
    assert.equal((await x402PayerState(f.client, paid.payment.payer)).balance, 0n, "the key is empty again");

    // The same key pays again once its last payment was collected, as a seller that ties credits to the paying key
    // needs. The seller refuses the first two paid requests, as one whose node is behind: the same payment is sent again.
    s.state.refuse = 2;
    const requestsBefore = s.state.paidRequests;
    const again = await pay();
    assert.equal(again.payment.payer, paid.payment.payer);
    assert.equal(again.collected, true);
    assert.equal(again.status, 200);
    assert.equal(s.state.paidRequests - requestsBefore, 3, "two refusals, then the same payment collected");
    assert.deepEqual(record, again.last);

    // Dust from anyone blocks the key until it is swept back to the vault, which a collected payment allows at once.
    const dust = encodeFunctionData({ abi: [{ type: "function", name: "transfer", inputs: [{ type: "address" }, { type: "uint256" }], outputs: [{ type: "bool" }], stateMutability: "nonpayable" }], functionName: "transfer", args: [paid.payment.payer, 1n] });
    await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: USDG_HOLDER, to: USDG, data: dust }) });
    await assert.rejects(pay(), /still holds USDG/);
    assert.equal((await x402Refund(f.client, f.wallets[3]!, vault, payerKey, record, (l) => {
        record = l;
      }))?.value,
      1n,
    );
    assert.equal((await pay()).collected, true);
  } finally {
    s.close();
  }
});

test("an uncollected payment goes back to the vault after its validBefore, and the key is not reused before", async () => {
  const payee = f.accounts[6]!.address;
  const key = generatePrivateKey();
  const payer = privateKeyToAccount(key).address;
  const t = await now();
  // Funded through the Gate as payX402WithKey does, but never sent to a seller: the payment stays with the key.
  const terms = { to: payee, value: PRICE, validAfter: t - 600n, validBefore: t + 120n, nonce: `0x${"ab".repeat(32)}` as const };
  const payment = await prepareX402Payer(f.client, vault, terms, key, null);
  const hash = await f.wallets[2]!.writeContract({ address: mortise.gate, abi: gateAbi, functionName: "execute", args: [vault, [actions.x402Payer(payment)]] });
  assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");
  assert.equal((await x402PayerState(f.client, payer)).balance, PRICE);

  let last: X402PayerLast = { nonce: payment.nonce, validBefore: payment.validBefore };
  const keep = (l: X402PayerLast) => {
    last = l;
  };
  const next = { ...terms, nonce: `0x${"cd".repeat(32)}` as const };
  await assert.rejects(prepareX402Payer(f.client, vault, next, key, last), /can still be collected/);
  // Without the record, the balance still refuses this key.
  await assert.rejects(prepareX402Payer(f.client, vault, next, key, null), /still holds USDG/);
  // Signed as the adapter wants it, the next payment is still refused while the key holds the first.
  const signature = await signUsdgAuthorization(f.client, key, { from: payer, ...next });
  await assert.rejects(planAction(f.client, vault, actions.x402Payer({ ...payment, ...next, signature })), (err) => mortiseErrorName(err) === "PayerNotEmpty");
  // A refund now would leave the signed authorization valid, to collect whatever the key holds next.
  await assert.rejects(x402Refund(f.client, f.wallets[3]!, vault, key, last, keep), /can still be collected/);

  await f.test.increaseTime({ seconds: 200 });
  await f.test.mine({ blocks: 1 });
  const vaultBefore = await f.client.readContract(balanceOf(vault));
  const refund = await x402Refund(f.client, f.wallets[3]!, vault, key, last, keep);
  assert.equal(refund?.value, PRICE);
  assert.equal((await f.client.readContract(balanceOf(vault))) - vaultBefore, PRICE, "back in the vault");
  assert.equal(await x402Refund(f.client, f.wallets[3]!, vault, key, last, keep), undefined, "nothing left to refund");
});

test("quantumSignal reads the ladder and the vault's Bellwether level at one block", async () => {
  const s = await quantumSignal(f.client, vault);
  assert.ok(s.signal >= 0 && s.signal <= 3);
  assert.ok(s.highestFallenBits >= 6n, "the 6-bit rung fell in the live proof");
  assert.equal(s.meaning.startsWith(`Level ${s.signal}:`), true);
  assert.deepEqual(s.vault, { address: vault, level: 0, pausedAtSignal: 0, canTrigger: false });
});
