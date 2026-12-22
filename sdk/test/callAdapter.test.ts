// Call adapter helpers: the refused list and the checks against the contract's source, then on a mainnet fork the
// live keeper adapter and lease of the protocol test, a full keeper setup in a new vault (direct and through a lease),
// and a two-step handover of the live test protocol to that vault.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";
import { encodeAbiParameters, encodeFunctionData, parseAbi, parseEther, toFunctionSelector, type Address, type Hex } from "viem";
import {
  CALL_ADAPTER_REFUSED,
  CALL_ADAPTER_V2_RESERVED,
  CALL_CHECK,
  ETH,
  KEEPER_SALT,
  actionReceipt,
  actions,
  buildRootOp,
  callAdapterAbi,
  callAdapterFactoryAbi,
  callAdapterFactoryV2Abi,
  callAdapterInfo,
  callAdapterSetup,
  callAdaptersOf,
  callArgs,
  callMarket,
  callSpec,
  callStepFor,
  checkCallSpecs,
  contractControl,
  createCallAdapter,
  createVault,
  ecdsaRootSigner,
  encodeCallSteps,
  erc20Abi,
  external,
  gate,
  generateLeaseSecret,
  leaseChainFor,
  leaseLinks,
  leaseSetup,
  leaseStatus,
  markets,
  mortise,
  mortiseErrorName,
  nextLeaseNumber,
  ownableAbi,
  predictCallAdapter,
  renewLease,
  sendActions,
  sendUserOpDirect,
  simulateActions,
  singleKeyRoot,
  takeover,
  v1MortiseFunctions,
  type CallSpec,
  type Root,
  type RootCall,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

// The live protocol test (10 Dec 2026): MortiseTestProtocol held by a Lock v2 vault, its keeper on a lease.
const PROTOCOL: Address = "0xCd63640Db7B89424D38b1E9dEb265Ef28CF6775F";
const G6_VAULT: Address = "0x98bADE46917c5e71d1Ff01F7566c07aF80D84B8c";
const G6_ADAPTER: Address = "0x5bfDC2BB49E14FFf98cEA034ED99629AC90ED8eB";
const G6_LEASE: Address = "0x127443312F3B9E4936a66Fc3A84930894967Fe5A";
const G6_BOT: Address = "0x0db681df063cDb67dA3dc0FEeCC37cc48de44D88";
const WETH = external.weth;
const DAY = 86_400n;

test("the SDK's refused list is the V2 contract's, and each selector is its signature's", () => {
  const refusedIn = (file: string) => {
    const src = readFileSync(new URL(`../../src/adapters/${file}`, import.meta.url), "utf8");
    const body = src.slice(src.indexOf("function _isRefused"), src.indexOf("for (uint256 i; i < refused.length"));
    return [...body.matchAll(/(0x[0-9a-f]{8})\)?,? \/\/ (\w+\([^)]*\))/g)].map((m) => [m[1]!, m[2]!] as const);
  };
  const v2 = refusedIn("MortiseCallAdapterV2.sol");
  assert.equal(v2.length, 96);
  assert.deepEqual(new Set(v2.map(([s]) => s)), new Set(Object.keys(CALL_ADAPTER_REFUSED)));
  // The first adapter refused a part of the same list.
  const v1 = refusedIn("MortiseCallAdapter.sol");
  assert.equal(v1.length, 55);
  for (const [sel] of v1) assert.ok(CALL_ADAPTER_REFUSED[sel as Hex], sel);
  for (const [sel, sig] of Object.entries(CALL_ADAPTER_REFUSED)) assert.equal(toFunctionSelector(`function ${sig}`), sel, sig);
});

test("call steps, words and specs encode as the adapter decodes them", () => {
  const args = callArgs("report(uint256)", [42_000n]);
  assert.equal(args, encodeAbiParameters([{ type: "uint256" }], [42_000n]));
  assert.equal(callArgs("poke()", []), "0x");
  const steps = [{ spec: 0, value: 5n, args }, { spec: 2, args: "0x" as Hex }];
  assert.equal(
    encodeCallSteps(steps),
    encodeAbiParameters([{ type: "tuple[]", components: [{ type: "uint256" }, { type: "uint256" }, { type: "bytes" }] }], [[[0n, 5n, args], [2n, 0n, "0x"]]]),
  );
  assert.throws(() => encodeCallSteps([]), /at least one/);
  const s = callSpec({ target: PROTOCOL, signature: "report(uint256)", rules: [{ arg: 0, check: "AtMost", value: 100_000n }] });
  assert.deepEqual(s, { target: PROTOCOL, selector: toFunctionSelector("function report(uint256)"), words: 1, maxValue: 0n, minInterval: 0, args: [{ index: 0, check: "AtMost", value: encodeAbiParameters([{ type: "uint256" }], [100_000n]) }] });
  assert.throws(() => callSpec({ target: PROTOCOL, signature: "setName(string)" }), /give shape/);
  assert.throws(() => callSpec({ target: PROTOCOL, signature: "setPair((uint256,uint256))" }), /raw words/);
  const fn = { index: 0, selector: s.selector, words: 1 };
  assert.deepEqual(callStepFor(fn, { signature: "report(uint256)", values: [7n] }), { spec: 0, value: 0n, args: encodeAbiParameters([{ type: "uint256" }], [7n]) });
  assert.throws(() => callStepFor(fn, { signature: "setFee(uint256)", values: [7n] }), /not setFee/);
  assert.throws(() => callStepFor(fn, { args: "0x" }), /takes 1 words/);
});

const callWordOf = (a: Address) => encodeAbiParameters([{ type: "address" }], [a]);

test("a dynamic argument's offset and length words are pinned, so a rule on its content binds", () => {
  const word = (n: bigint) => encodeAbiParameters([{ type: "uint256" }], [n]);
  // setName("abc"): offset 0x20 at word 0, length 3 at word 1, the content at word 2.
  const name = callSpec({ target: PROTOCOL, signature: "setName(string)", shape: ["abc"] });
  assert.equal(name.words, 3);
  assert.deepEqual(name.args, [{ index: 0, check: "Equal", value: word(32n) }, { index: 1, check: "Equal", value: word(3n) }]);
  // Two dynamic arguments around a fixed one, with a rule on the fixed one and on the first array element.
  const s = callSpec({
    target: PROTOCOL,
    signature: "setList(bytes,uint256,address[])",
    shape: ["0x1234", 7n, [PROTOCOL, PROTOCOL]],
    rules: [{ arg: 1, check: "AtMost", value: 10n }, { word: 6, check: "Equal", value: PROTOCOL }],
  });
  const encoded = callArgs("setList(bytes,uint256,address[])", ["0x1234", 7n, [PROTOCOL, PROTOCOL]]);
  assert.equal(s.words, (encoded.length - 2) / 64);
  const at = (i: number) => `0x${encoded.slice(2 + i * 64, 2 + (i + 1) * 64)}`;
  // bytes: offset at word 0 pointing to word 3 (its length); address[]: offset at word 2 pointing to word 5.
  assert.deepEqual(
    s.args.map((r) => [r.index, r.check, r.value]),
    [[0, "Equal", at(0)], [1, "AtMost", word(10n)], [2, "Equal", at(2)], [3, "Equal", at(3)], [5, "Equal", at(5)], [6, "Equal", callWordOf(PROTOCOL)]],
  );
  checkCallSpecs([s]);
  // The same lengths fit the spec; other lengths do not.
  callStepFor({ index: 0, selector: s.selector, words: s.words }, { signature: "setList(bytes,uint256,address[])", values: ["0xabcd", 9n, [WETH, PROTOCOL]] });
  assert.throws(() => callStepFor({ index: 0, selector: s.selector, words: s.words }, { signature: "setList(bytes,uint256,address[])", values: ["0xabcd", 9n, [WETH]] }), /takes/);
  assert.throws(() => callSpec({ target: PROTOCOL, signature: "setName(string)", shape: ["abc"], rules: [{ arg: 0, check: "Equal", value: 1n }] }), /rule its content by word/);
  assert.throws(() => callSpec({ target: PROTOCOL, signature: "setName(string)", shape: ["abc"], rules: [{ word: 1, check: "AtMost", value: 9n }] }), /pins it already/);
  assert.throws(() => callSpec({ target: PROTOCOL, signature: "report(uint256)", shape: [1n] }), /leave shape out/);
});

// Specs that break exactly one creation rule each, with the error the adapter's constructor gives.
const w = (n: bigint) => encodeAbiParameters([{ type: "uint256" }], [n]);
const base: CallSpec = { target: PROTOCOL, selector: "0x12345678", words: 2, maxValue: 0n, minInterval: 0, args: [] };
const badSpecs: [Partial<CallSpec>, RegExp, string][] = [
  [{ target: "0x0000000000000000000000000000000000000001" }, /reserved/, "ReservedTarget"],
  [{ selector: "0xa9059cbb" }, /transfer\(address,uint256\) is refused/, "RefusedSelector"],
  [{ words: 33 }, /0 to 32/, "TooManyWords"],
  [{ selector: "0x00000000", words: 1 }, /plain ETH send/, "EmptyCallWithArgs"],
  [{ args: [{ index: 2, check: "AtMost", value: w(1n) }] }, /past the function/, "BadArgRule"],
  [{ args: [{ index: 1, check: "AtMost", value: w(1n) }, { index: 0, check: "AtMost", value: w(1n) }] }, /increasing/, "BadArgRule"],
  [{ args: [{ index: 0, check: "Vault", value: w(1n) }] }, /value zero/, "BadArgRule"],
  [{ args: [{ index: 0, check: "AtLeast", value: w(1n) }] }, /needs AtMost/, "BadArgRule"],
  [{ args: [{ index: 0, check: "SignedAtLeast", value: w(1n) }, { index: 0, check: "AtMost", value: w(9n) }] }, /needs SignedAtMost/, "BadArgRule"],
  [{ args: [{ index: 0, check: "SignedAtMost", value: w(9n) }] }, /needs SignedAtLeast/, "BadArgRule"],
  [{ target: mortise.gate }, /is a Mortise contract/, "ReservedTarget"],
  [{ target: mortise.router }, /is a Mortise contract/, "ReservedTarget"],
  [{ target: mortise.agentLeasesV2 }, /is a Mortise contract/, "ReservedTarget"],
  [{ selector: "0xd505accf" }, /permit\(/, "RefusedSelector"],
  [{ selector: "0x5c19a95c" }, /delegate\(address\) is refused/, "RefusedSelector"],
];
const manyTokens = Array.from({ length: 17 }, (_, i) => `0x${(i + 2).toString(16).padStart(40, "0")}` as Address);
const badLists: [CallSpec[], Address[], RegExp, string][] = [
  [[], [], /at least one/, "NoSpecs"],
  [Array(65).fill(base), [], /at most 64/, "TooManySpecs"],
  [[base], manyTokens, /at most 16/, "TooManyWatched"],
  [[base], [WETH, WETH], /twice/, "DuplicateWatched"],
  [[base], ["0x0000000000000000000000000000000000000000"], /address zero/, "ZeroAddress"],
];
const goodSpec: CallSpec = { ...base, args: [{ index: 0, check: "AtLeast", value: w(1n) }, { index: 0, check: "AtMost", value: w(9n) }, { index: 1, check: "Vault", value: w(0n) }] };
// A signed range, and the buyback burner and fee splitter, which a vault that owns them may keep.
const signedSpec: CallSpec = { ...base, args: [{ index: 0, check: "SignedAtMost", value: w(9n) }, { index: 0, check: "SignedAtLeast", value: w(1n) }] };
const show = (x: unknown) => JSON.stringify(x, (_, v) => (typeof v === "bigint" ? `${v}` : v));

test("checkCallSpecs refuses what the adapter's constructor refuses", () => {
  for (const [change, why] of badSpecs) assert.throws(() => checkCallSpecs([{ ...base, ...change }]), why, show(change));
  for (const [specs, watched, why] of badLists) assert.throws(() => checkCallSpecs(specs, watched), why);
  assert.throws(() => checkCallSpecs([{ ...base, args: [{ index: 0, check: "toString" as never, value: w(1n) }] }]), /unknown check/);
  checkCallSpecs([goodSpec], [WETH]);
  checkCallSpecs([signedSpec]);
  checkCallSpecs([{ ...base, target: mortise.burner }, { ...base, target: mortise.feeSplitter, selector: "0x12345679" }]);
});

let f: Awaited<ReturnType<typeof startFork>>;
before(async () => {
  f = await startFork();
});
after(() => f?.stop());

test("the SDK's reserved targets are the live V2 factory's, in its order", async () => {
  const live = await f.client.readContract({ address: mortise.callAdaptersV2, abi: callAdapterFactoryV2Abi, functionName: "reservedTargets" });
  assert.deepEqual(live, CALL_ADAPTER_V2_RESERVED);
  assert.equal(live.length, 73);
});

test("the factory refuses each of those lists with the constructor's own error, and creates the good one", async () => {
  // Encoded by hand: createCallAdapter runs checkCallSpecs first and would refuse them before the chain sees them.
  const create = (specs: CallSpec[], watched: Address[]) =>
    f.client.call({
      account: f.accounts[0]!.address,
      to: mortise.callAdaptersV2,
      data: encodeFunctionData({
        abi: callAdapterFactoryV2Abi,
        functionName: "create",
        args: [specs.map((x) => ({ ...x, args: x.args.map((r) => ({ index: r.index, check: CALL_CHECK[r.check], value: r.value })) })), watched, KEEPER_SALT],
      }),
    });
  const refusal = async (specs: CallSpec[], watched: Address[]) => {
    try {
      await create(specs, watched);
      return "created";
    } catch (e) {
      return mortiseErrorName(e);
    }
  };
  for (const [change, , name] of badSpecs) assert.equal(await refusal([{ ...base, ...change }], []), name, show(change));
  for (const [specs, watched, , name] of badLists) assert.equal(await refusal(specs, watched), name, `${specs.length} specs, ${watched.length} watched`);
  assert.equal(await refusal([signedSpec], []), "created");
  const made = await create([goodSpec], [WETH]);
  assert.equal(made.data && `0x${made.data.slice(-40)}`.toLowerCase(), (await predictCallAdapter(f.client, [goodSpec], [WETH])).toLowerCase());
});

test("the live keeper adapter, from the first factory, reads back as listed", async () => {
  const info = await callAdapterInfo(f.client, G6_ADAPTER, G6_VAULT);
  assert.equal(info.version, 1);
  assert.equal(info.gate, mortise.gate);
  assert.deepEqual(info.watched, []);
  assert.equal(info.functions.length, 1);
  const fn = info.functions[0]!;
  const spec = callSpec({ target: PROTOCOL, signature: "report(uint256)", rules: [{ arg: 0, check: "AtMost", value: 100_000n }] });
  assert.deepEqual({ target: fn.target, selector: fn.selector, words: fn.words, maxValue: fn.maxValue, minInterval: fn.minInterval, args: fn.args }, spec);
  assert.equal(fn.enabled, true);
  assert.equal(fn.market, markets.callAdapter(0, PROTOCOL, spec.selector));
  assert.equal(fn.market, callMarket(0, PROTOCOL, spec.selector));
  // The app made it with the keeper salt on the first factory; the same list now makes a V2 adapter.
  const v1 = await f.client.readContract({ address: mortise.callAdapters, abi: callAdapterFactoryAbi, functionName: "predict", args: [[{ ...spec, args: spec.args.map((r) => ({ index: r.index, check: CALL_CHECK[r.check], value: r.value })) }], [], KEEPER_SALT] });
  assert.equal(v1, G6_ADAPTER);
  assert.notEqual(await predictCallAdapter(f.client, [spec]), G6_ADAPTER);
  assert.deepEqual(await callAdaptersOf(f.client, G6_VAULT, G6_LEASE), [G6_ADAPTER]);
  assert.deepEqual(await callAdaptersOf(f.client, G6_VAULT, G6_BOT), []);
  await assert.rejects(callAdapterInfo(f.client, mortise.weth, G6_VAULT), /not created by a Mortise call adapter factory/);
  // WETH has no owner(): its fallback answers with no data, which reads as no owner rather than an error.
  const weth = (await contractControl(f.client, G6_VAULT, [WETH])).contracts[0]!;
  assert.equal(weth.owner, undefined);
  assert.equal(weth.held, false);
  const control = await contractControl(f.client, G6_VAULT, [PROTOCOL]);
  assert.equal(control.contracts[0]!.held, true);
  assert.equal(control.contracts[0]!.owner, G6_VAULT);
});

test("the live bot's report runs through its lease while the lease is renewed, and nothing past its limit", async () => {
  const report = (n: bigint) => [actions.call(G6_ADAPTER, [{ spec: 0, args: callArgs("report(uint256)", [n]) }])];
  const st = await leaseStatus(f.client, G6_LEASE);
  if (st.canAct) {
    await simulateActions(f.client, G6_BOT, G6_VAULT, report(42n), G6_LEASE);
    await assert.rejects(simulateActions(f.client, G6_BOT, G6_VAULT, report(100_001n), G6_LEASE), (e) => mortiseErrorName(e) === "ArgNotAllowed");
  } else {
    // The owner stopped renewing: the lease refuses before the Gate is asked.
    await assert.rejects(simulateActions(f.client, G6_BOT, G6_VAULT, report(42n), G6_LEASE), (e) => mortiseErrorName(e) === "LeaseExpired" || mortiseErrorName(e) === "LeaseEnded");
  }
});

// A new vault with an ECDSA root keeps a WETH keeper: deposit() with ETH, once an hour; withdraw(uint256) up to a
// limit; and a plain ETH send that is listed but never turned on.
let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;
let adapter: Address;
const specs: CallSpec[] = [];
const send = async (call: RootCall) => {
  const r = await sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner] }));
  assert.equal(r.success, true);
};
const wethOf = (a: Address) => f.client.readContract({ address: WETH, abi: erc20Abi, functionName: "balanceOf", args: [a] });

test("an owner lists a keeper, an agent runs it inside every limit, and the adapter refuses the rest", async () => {
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 701n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.1") });
  // Enough WETH in the vault that only the cap, not the balance, can stop a withdrawal.
  const wait = async (hash: Hex) => assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");
  await wait(await f.wallets[0]!.writeContract({ address: WETH, abi: parseAbi(["function deposit() payable"]), functionName: "deposit", value: parseEther("0.02") }));
  await wait(await f.wallets[0]!.writeContract({ address: WETH, abi: erc20Abi, functionName: "transfer", args: [vault, parseEther("0.02")] }));
  specs.push(
    callSpec({ target: WETH, signature: "deposit()", maxValue: parseEther("0.01"), minInterval: 3600 }),
    callSpec({ target: WETH, signature: "withdraw(uint256)", rules: [{ arg: 0, check: "AtMost", value: parseEther("0.005") }] }),
    { target: WETH, selector: "0x00000000", words: 0, maxValue: parseEther("0.001"), minInterval: 0, args: [] },
  );
  adapter = await predictCallAdapter(f.client, specs, [WETH]);
  const agent = f.accounts[2]!.address;
  await send({
    kind: "execute",
    calls: [
      createCallAdapter(specs, [WETH]),
      gate.setAgent(agent, (await f.client.getBlock()).timestamp + DAY),
      ...callAdapterSetup({ actor: agent, adapter, specs, enable: [0, 1], caps: [{ token: ETH, limit: parseEther("0.03"), period: DAY }, { token: WETH, limit: parseEther("0.01"), period: DAY }] }),
    ],
  });
  const info = await callAdapterInfo(f.client, adapter, vault);
  assert.equal(info.version, 2);
  assert.deepEqual(info.functions.map((x) => x.enabled), [true, true, false]);
  assert.deepEqual(await callAdaptersOf(f.client, vault, agent, { fromBlock: (await f.client.getBlockNumber()) - 5n }), [adapter]);

  const [dep, wd] = info.functions as [typeof info.functions[0], typeof info.functions[0]];
  const deposit = (value: bigint) => actions.call(adapter, [callStepFor(dep, { signature: "deposit()", values: [], value })]);
  const withdraw = (n: bigint) => actions.call(adapter, [callStepFor(wd, { signature: "withdraw(uint256)", values: [n] })]);
  const wallet = f.wallets[2]!;
  const before = await wethOf(vault);
  const r = await actionReceipt(f.client, await sendActions(f.client, wallet, vault, [deposit(parseEther("0.01"))]));
  assert.deepEqual(r.executed, [{ adapter, market: dep.market }]);
  assert.equal(await wethOf(vault), before + parseEther("0.01"));

  const name = async (a: ReturnType<typeof deposit>) => {
    try {
      await simulateActions(f.client, wallet.account.address, vault, [a]);
      return "ok";
    } catch (e) {
      return mortiseErrorName(e);
    }
  };
  assert.equal(await name(deposit(parseEther("0.001"))), "TooSoon");
  assert.equal(await name(withdraw(parseEther("0.006"))), "ArgNotAllowed");
  assert.equal(await name(actions.call(adapter, [{ spec: 2, value: 1n, args: "0x" }])), "NotEnabled");
  assert.equal(await name(actions.call(adapter, [{ spec: 3, args: "0x" }])), "UnknownSpec");
  await f.test.increaseTime({ seconds: 3601 });
  await f.test.mine({ blocks: 1 });
  assert.equal(await name(deposit(parseEther("0.011"))), "ValueTooHigh");
  // Two calls in one batch: an ETH deposit and a withdrawal, inside the caps.
  const both = actions.call(adapter, [callStepFor(dep, { signature: "deposit()", values: [], value: parseEther("0.002") }), callStepFor(wd, { signature: "withdraw(uint256)", values: [parseEther("0.005")] })]);
  await actionReceipt(f.client, await sendActions(f.client, wallet, vault, [both]));
  assert.equal(await wethOf(vault), before + parseEther("0.007"));
  assert.ok((await f.client.readContract({ address: adapter, abi: callAdapterAbi, functionName: "lastCall", args: [vault, 0n] })) > 0n);
  // The WETH cap counts each action's net outflow: 0.003 so far, so one more 0.005 fits under 0.01 and two do not.
  assert.equal(await name(withdraw(parseEther("0.005"))), "ok");
  await assert.rejects(sendActions(f.client, wallet, vault, [withdraw(parseEther("0.005")), withdraw(parseEther("0.005"))]), (e) => mortiseErrorName(e) === "CapExceeded");
});

test("the same keeper runs through an agent lease, only while the owner renews it", async () => {
  const operator = f.accounts[3]!;
  const number = await nextLeaseNumber(f.client, vault, operator.address);
  const chain = await leaseChainFor(f.client, generateLeaseSecret(), { vault, operator: operator.address, number, step: 3600n, maxAhead: 3600n, kill: false });
  const { lease, calls } = await leaseSetup(f.client, chain, (await f.client.getBlock()).timestamp + DAY);
  await send({ kind: "execute", calls: [...calls, ...callAdapterSetup({ actor: lease, adapter, specs, enable: [1], caps: [{ token: WETH, limit: parseEther("0.001"), period: DAY }] })] });
  assert.deepEqual(await callAdaptersOf(f.client, vault, lease, { fromBlock: (await f.client.getBlockNumber()) - 5n }), [adapter]);
  const wd = (await callAdapterInfo(f.client, adapter, vault)).functions[1]!;
  const action = actions.call(adapter, [callStepFor(wd, { signature: "withdraw(uint256)", values: [parseEther("0.001")] })]);
  await assert.rejects(simulateActions(f.client, operator.address, vault, [action], lease), (e) => mortiseErrorName(e) === "LeaseExpired");
  await renewLease(f.client, f.wallets[0]!, lease, await leaseLinks(f.client, lease, chain, 1));
  const before = await wethOf(vault);
  await actionReceipt(f.client, await sendActions(f.client, f.wallets[3]!, vault, [action], { lease }));
  assert.equal(await wethOf(vault), before - parseEther("0.001"));
});

test("the live test protocol is handed over to the new vault in two steps", async () => {
  // On the fork only: the vault that holds it proposes the new vault, which accepts in a root operation.
  await f.test.impersonateAccount({ address: G6_VAULT });
  await f.test.setBalance({ address: G6_VAULT, value: parseEther("1") });
  const propose = takeover.propose(PROTOCOL, vault);
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: G6_VAULT, to: propose.to, data: propose.data }) });
  await f.test.stopImpersonatingAccount({ address: G6_VAULT });
  assert.equal(await f.client.readContract({ address: PROTOCOL, abi: ownableAbi, functionName: "pendingOwner" }), vault);
  assert.equal((await contractControl(f.client, vault, [PROTOCOL])).contracts[0]!.held, false);
  await send({ kind: "execute", calls: [takeover.accept(PROTOCOL)] });
  const after = (await contractControl(f.client, vault, [PROTOCOL])).contracts[0]!;
  assert.equal(after.owner, vault);
  assert.equal(after.pendingOwner, undefined);
  assert.equal(after.held, true);
});

test("a first-factory adapter that calls a Mortise contract is never given to an actor; the live keeper adapter still is", async () => {
  // The first factory still accepts a list the V2 factory refuses: BellwetherGuard.setLevel under a lone signed bound,
  // and a read of the live lease, a contract that names the Gate as its GATE.
  const listed = [
    callSpec({ target: mortise.bellwetherGuard, signature: "setLevel(uint8)", rules: [{ arg: 0, check: "SignedAtMost", value: 127n }] }),
    callSpec({ target: G6_LEASE, signature: "ended()" }),
  ];
  const args = [listed.map((x) => ({ ...x, args: x.args.map((r) => ({ index: r.index, check: CALL_CHECK[r.check], value: r.value })) })), [], KEEPER_SALT] as const;
  const { request, result: bad } = await f.client.simulateContract({ address: mortise.callAdapters, abi: callAdapterFactoryAbi, functionName: "create", args, account: f.wallets[0]!.account! });
  assert.equal((await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.writeContract(request) })).status, "success");
  assert.deepEqual(
    (await v1MortiseFunctions(f.client, bad)).map((x) => [x.index, x.target]),
    [
      [0, mortise.bellwetherGuard],
      [1, G6_LEASE],
    ],
  );
  assert.deepEqual(await v1MortiseFunctions(f.client, G6_ADAPTER), []);
  assert.deepEqual(await v1MortiseFunctions(f.client, mortise.weth), []);

  const actor = f.accounts[2]!.address;
  const build = (call: RootCall) => buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner] });
  await assert.rejects(build({ kind: "single", call: gate.setAdapterAccess(actor, bad, true) }), /comes from the first factory and its function 0 calls Mortise contract/);
  await assert.rejects(build({ kind: "single", call: gate.setMarket(bad, callMarket(1, G6_LEASE, listed[1]!.selector), true) }), /its function 1 calls Mortise contract/);
  // Taking access away reads nothing and is signed; so is giving the live keeper adapter, whose target is not Mortise's.
  await build({ kind: "single", call: gate.setAdapterAccess(actor, bad, false) });
  await build({ kind: "single", call: gate.setMarket(bad, callMarket(0, mortise.bellwetherGuard, listed[0]!.selector), false) });
  await build({ kind: "single", call: gate.setAdapterAccess(actor, G6_ADAPTER, true) });

  // An adapter not deployed yet: the first factory is refused even in the operation that would create it, and access to
  // an address with no code is given only where the same operation creates it through the V2 factory.
  const fresh = [callSpec({ target: WETH, signature: "deposit()", maxValue: parseEther("0.01") })];
  const firstArgs = [fresh.map((x) => ({ ...x, args: [] })), [], KEEPER_SALT] as const;
  const firstNext = await f.client.readContract({ address: mortise.callAdapters, abi: callAdapterFactoryAbi, functionName: "predict", args: firstArgs });
  const firstCreate = { to: mortise.callAdapters, value: 0n, data: encodeFunctionData({ abi: callAdapterFactoryAbi, functionName: "create", args: firstArgs }) };
  await assert.rejects(build({ kind: "execute", calls: [firstCreate, gate.setAdapterAccess(actor, firstNext, true)] }), /first call adapter factory/);
  await assert.rejects(build({ kind: "single", call: gate.setAdapterAccess(actor, firstNext, true) }), /has no code yet/);
  const v2Next = await predictCallAdapter(f.client, fresh);
  assert.equal(await f.client.getCode({ address: v2Next }), undefined);
  await assert.rejects(build({ kind: "single", call: gate.setMarket(v2Next, callMarket(0, WETH, fresh[0]!.selector), true) }), /has no code yet/);
  await build({ kind: "execute", calls: [...callAdapterSetup({ actor, adapter: v2Next, specs: fresh, enable: [0] }), createCallAdapter(fresh)] });
});
