// Signed requests: the checks, the canonical text the agent signs, and the link round trip. No chain needed.
import { test } from "node:test";
import assert from "node:assert/strict";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { checkRequest, mortise, requestLeaseNumber, requestSecret, REQUEST_LEASE_NUMBER_MAX, REQUEST_LEASE_NUMBER_MIN, readRequest, requestLink, requestMessage, signRequest, REQUEST_MAX_AGE, type ChangeRequest, type VaultRequest } from "@mortiseagentvault/sdk";

const agent = privateKeyToAccount(generatePrivateKey());
const now = 1_800_000_000;
const USDG = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const SECRET = "0x1111111111111111111111111111111111111111111111111111111111111111";

const vaultReq = (o: Partial<VaultRequest> = {}): VaultRequest => ({
  v: 1,
  kind: "vault",
  chainId: 4663,
  agent: agent.address,
  issuedAt: now,
  lease: { step: 86_400, ahead: 604_800, secret: SECRET },
  owner: null,
  plug: { adapter: mortise.x402Payer, market: { a: "0xf0cc2fe5a90a3bb784de818f6e2061fd99c236bf", limit: "2" }, cap: { token: USDG, amount: "50", days: 30 } },
  bellwether: 2,
  signer: false,
  note: "Pays for model calls",
  ...o,
});
const changeReq = (o: Partial<ChangeRequest> = {}): ChangeRequest => ({
  v: 1,
  kind: "change",
  chainId: 4663,
  vault: "0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70",
  actor: "0x10d67377a4EBD29c348e8A78515ba21CDF609a98",
  issuedAt: now,
  plugs: [{ adapter: mortise.uniswapV3, market: { a: "0x0000000000000000000000000000000000000abc" }, caps: [{ token: "ETH", amount: "0.1", days: 1 }], floors: [{ sell: "ETH", buy: USDG, price: "3000" }] }],
  note: "",
  ...o,
});
const fragmentOf = (link: string) => link.slice(link.indexOf("#"));

test("a signed vault request round-trips through its link and names its signer", async () => {
  const link = requestLink(await signRequest(agent, vaultReq()));
  assert.ok(link.startsWith("https://app.mortiseagentvault.xyz/create/#r="));
  const { request, signer } = await readRequest(fragmentOf(link), now + 60);
  assert.equal(signer, agent.address);
  assert.deepEqual(request, checkRequest(vaultReq()));
});

test("a signed change request opens the request screen of its vault", async () => {
  const link = requestLink(await signRequest(agent, changeReq()));
  assert.ok(link.startsWith("https://app.mortiseagentvault.xyz/request/?v=0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70#r="));
  const { request, signer } = await readRequest(fragmentOf(link), now);
  assert.equal(signer, agent.address);
  assert.equal(request.kind, "change");
});

test("the signed text does not depend on key order or address case", () => {
  const a = vaultReq();
  const b = JSON.parse(JSON.stringify({ note: a.note, signer: a.signer, bellwether: a.bellwether, plug: a.plug, lease: { secret: SECRET.toUpperCase().replace("0X", "0x"), ahead: 604_800, step: 86_400 }, owner: null, issuedAt: a.issuedAt, agent: a.agent.toLowerCase(), chainId: 4663, kind: "vault", v: 1 }));
  assert.equal(requestMessage(b), requestMessage(a));
});

test("a changed value in the link no longer recovers the agent", async () => {
  const signed = await signRequest(agent, vaultReq());
  const tampered = { ...signed, request: { ...signed.request, plug: { ...(signed.request as VaultRequest).plug!, cap: { token: USDG, amount: "5000", days: 30 } } } };
  const { signer } = await readRequest(fragmentOf(requestLink(tampered)), now);
  assert.notEqual(signer, agent.address);
});

test("old, future and malformed links are refused", async () => {
  const fragment = fragmentOf(requestLink(await signRequest(agent, vaultReq())));
  await assert.rejects(readRequest(fragment, now + REQUEST_MAX_AGE + 1), /older than 7 days/);
  await assert.rejects(readRequest(fragment, now - 3_600), /in the future/);
  await assert.rejects(readRequest("#x=1", now), /no request/);
  await assert.rejects(readRequest("#r=e30", now), /missing "request"/);
  await assert.rejects(readRequest(`${fragment}A`, now), /invalid request/);
});

test("the checks refuse what the app would not sign as asked", () => {
  const bad = (r: unknown, re: RegExp) => assert.throws(() => checkRequest(r), re);
  bad({ ...vaultReq(), extra: 1 }, /unknown field "extra"/);
  bad(vaultReq({ chainId: 1 }), /chainId must be 4663/);
  bad(vaultReq({ agent: "0x10D67377a4EBD29c348e8A78515ba21CDF609a98" as never }), /agent must be an address/);
  bad(vaultReq({ lease: { step: 7_200, ahead: 86_400, secret: SECRET } }), /lease.step/);
  bad(vaultReq({ lease: { step: 604_800, ahead: 86_400, secret: SECRET } }), /lease.ahead/);
  bad(vaultReq({ lease: { step: 86_400, ahead: 86_400, secret: "0x12" } }), /lease.secret/);
  bad(vaultReq({ owner: agent.address }), /owner is the agent's own key/);
  const { owner: _, ...noOwner } = vaultReq();
  bad(noOwner, /missing "owner"/);
  bad(vaultReq({ bellwether: 3 as never }), /bellwether/);
  bad(vaultReq({ note: "line\nbreak" }), /note must be printable/);
  bad(vaultReq({ plug: null as never }), /plug must be an object/);
  bad(vaultReq({ note: "x".repeat(281) }), /note must be printable/);
  // Plugged at creation only through the create form's markets.
  bad(vaultReq({ plug: { adapter: mortise.oneInchV2, market: { a: "ETH", b: USDG }, cap: { token: "ETH", amount: "1", days: 1 } } }), /not at creation/);
  bad(vaultReq({ plug: { adapter: mortise.dca, cap: { token: "ETH", amount: "1", days: 1 } } }), /not an adapter a request can name/);
  bad(vaultReq({ plug: { adapter: mortise.x402Payer, market: { a: USDG }, cap: { token: "ETH", amount: "1", days: 1 } } }), /missing "limit"/);
  bad(vaultReq({ plug: { adapter: mortise.x402Payer, market: { a: USDG, limit: "0" }, cap: { token: "ETH", amount: "1", days: 1 } } }), /above zero/);
  bad(vaultReq({ plug: { adapter: mortise.weth, market: { a: USDG }, cap: { token: "ETH", amount: "1", days: 1 } } }), /unknown field "a"/);
  bad(vaultReq({ plug: { adapter: mortise.weth, cap: { token: "USDG", amount: "1", days: 1 } } }), /"ETH" or a token address/);
  bad(vaultReq({ plug: { adapter: mortise.weth, cap: { token: "ETH", amount: "1e3", days: 1 } } }), /decimal number/);
  bad(vaultReq({ plug: { adapter: mortise.weth, cap: { token: "ETH", amount: "1", days: 0 } } }), /days/);
  bad(changeReq({ plugs: [] }), /plugs must be a list of 1 to 4/);
  bad(changeReq({ plugs: [changeReq().plugs[0]!, changeReq().plugs[0]!] }), /same adapter twice/);
  bad(changeReq({ plugs: [{ adapter: mortise.uniswapV4, market: { a: "0x12" }, caps: [], floors: [] }] }), /64 hex/);
  bad(changeReq({ plugs: [{ adapter: mortise.uniswapV3, market: { a: "0x0000000000000000000000000000000000000abc" }, caps: [], floors: [{ sell: "ETH", buy: "ETH", price: "1" }] }] }), /same token/);
  bad(changeReq({ plugs: [{ adapter: mortise.weth, caps: [{ token: "ETH", amount: "1", days: 1 }, { token: "ETH", amount: "2", days: 7 }], floors: [] }] }), /two caps name the same token/);
  bad(changeReq({ plugs: [{ adapter: mortise.weth, caps: [{ token: "ETH", amount: "1", days: 1 }], floors: [] }, { adapter: mortise.uniswapV3, market: { a: USDG }, caps: [{ token: "ETH", amount: "2", days: 1 }], floors: [] }] }), /two caps name the same token/);
  bad(changeReq({ plugs: [{ adapter: mortise.uniswapV3, market: { a: USDG }, caps: [], floors: [{ sell: "ETH", buy: USDG, price: "1" }, { sell: "ETH", buy: USDG.toLowerCase(), price: "2" }] }] }), /two floors/);
  const ZERO = "0x0000000000000000000000000000000000000000";
  bad(changeReq({ plugs: [{ adapter: mortise.weth, caps: [{ token: "ETH", amount: "1", days: 1 }, { token: ZERO, amount: "9", days: 1 }], floors: [] }] }), /two caps name the same token/);
  bad(changeReq({ plugs: [{ adapter: mortise.uniswapV3, market: { a: USDG }, caps: [], floors: [{ sell: "ETH", buy: ZERO, price: "1" }] }] }), /same token/);
  bad({ v: 2, kind: "vault" }, /version 2/);
  bad({ v: 1, kind: "other" }, /kind must be/);
});

test("a market a kind does not need may be left out, and one it needs may not", () => {
  assert.equal(checkRequest(vaultReq({ plug: { adapter: mortise.weth, cap: { token: "ETH", amount: "1", days: 1 } } })).kind, "vault");
  assert.equal(checkRequest(changeReq({ plugs: [{ adapter: mortise.priors, caps: [], floors: [] }] })).kind, "change");
  assert.throws(() => checkRequest(changeReq({ plugs: [{ adapter: mortise.transfer, market: { a: USDG }, caps: [], floors: [] }] })), /missing "recipient"/);
});

test("a lease number depends on the secret and the vault, and falls in its range", () => {
  const v1 = "0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70" as const;
  const v2 = "0x10d67377a4EBD29c348e8A78515ba21CDF609a98" as const;
  const seen = new Set<bigint>();
  for (let i = 0; i < 100; i++) {
    const s = requestSecret();
    assert.match(s, /^0x[0-9a-f]{64}$/);
    for (const v of [v1, v2]) {
      const n = requestLeaseNumber(s, v);
      assert.ok(n >= BigInt(REQUEST_LEASE_NUMBER_MIN) && n <= BigInt(REQUEST_LEASE_NUMBER_MAX));
      seen.add(n);
    }
  }
  assert.equal(seen.size, 200, "another secret or another vault gives another number");
  assert.equal(requestLeaseNumber(SECRET, v1), requestLeaseNumber(SECRET, v1.toLowerCase() as never), "address case does not matter");
});
