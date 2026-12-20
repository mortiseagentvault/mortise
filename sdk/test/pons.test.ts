// Pons v3 creator fees: the claim list and steps offline, then on a mainnet fork a creator moves a live launch's fees
// to a new vault, a keeper on a lease claims them through the claim adapter, and the root keeps the Pons controls.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { encodeAbiParameters, encodeFunctionData, parseAbi, parseEther, toFunctionSelector, zeroAddress, type Address, type Hex } from "viem";
import {
  actionReceipt,
  actions,
  buildRootOp,
  callAdapterInfo,
  callAdapterSetup,
  checkCallSpecs,
  createCallAdapter,
  createVault,
  ecdsaRootSigner,
  generateLeaseSecret,
  leaseChainFor,
  leaseLinks,
  leaseSetup,
  mortiseErrorName,
  nextLeaseNumber,
  checkPonsSplit,
  gateAbi,
  mortise,
  ponsAssets,
  ponsClaimSpecs,
  ponsClaimSteps,
  ponsCredits,
  ponsFeeEscrowAbi,
  ponsLaunch,
  ponsMoveFees,
  ponsSetBuyback,
  ponsSplitAmounts,
  ponsSplitRun,
  ponsSplitSetup,
  ponsV3,
  predictCallAdapter,
  renewLease,
  reviewLockV2Call,
  revertData,
  sendActions,
  sendUserOpDirect,
  simulateActions,
  singleKeyRoot,
  type Root,
  type RootCall,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

// Live launches used by the Solidity fork tests of 16 Dec 2026: one quoted in ETH with an EOA creator, one quoted in an ERC-20.
const ETH_LAUNCH: Address = "0xfb31B2345387AaeF9eC2Bb8D7f25827A02b643DA";
const ERC20_LAUNCH: Address = "0x658433Ee92103Ca5975F258b993358A64c045C30";
const ERC20_QUOTE: Address = "0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC";
const HOOK: Address = "0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc";
// The address the Mortise app shows for ETH_LAUNCH's claim adapter, read from the factory on 16 Dec 2026.
const APP_ADAPTER: Address = "0xD857a245D9ee6456cFdDe0B9ae8DC1DFF2C570AD";
const DAY = 86_400n;
const word = (a: Address) => encodeAbiParameters([{ type: "address" }], [a]);

test("the claim list is claim() and one fixed claimToken per token asset, and nothing else", () => {
  const eth = ponsClaimSpecs({ token: ETH_LAUNCH, pairToken: zeroAddress });
  assert.deepEqual(
    eth.map((s) => [s.target, s.selector, s.words, s.maxValue, s.minInterval, s.args]),
    [
      [ponsV3.feeEscrow, toFunctionSelector("claim()"), 0, 0n, 0, []],
      [ponsV3.feeEscrow, toFunctionSelector("claimToken(address)"), 1, 0n, 0, [{ index: 0, check: "Equal", value: word(ETH_LAUNCH) }]],
    ],
  );
  const erc = ponsClaimSpecs({ token: ERC20_LAUNCH, pairToken: ERC20_QUOTE });
  assert.equal(erc.length, 3);
  assert.deepEqual(erc[2]!.args, [{ index: 0, check: "Equal", value: word(ERC20_QUOTE) }]);
  // Mixed or lower case gives the same list, so the same adapter.
  assert.deepEqual(ponsClaimSpecs({ token: ETH_LAUNCH.toLowerCase() as Address, pairToken: zeroAddress }), eth);
  checkCallSpecs(eth);
  checkCallSpecs(erc);
  assert.deepEqual(ponsAssets({ token: ERC20_LAUNCH, pairToken: ERC20_QUOTE }), [zeroAddress, ERC20_LAUNCH, ERC20_QUOTE]);
});

test("the claim steps cover every credit above zero, at its index in the list", () => {
  const launch = { token: ERC20_LAUNCH, pairToken: ERC20_QUOTE };
  const steps = ponsClaimSteps(launch, [
    { asset: zeroAddress, amount: 5n },
    { asset: ERC20_LAUNCH, amount: 0n },
    { asset: ERC20_QUOTE, amount: 7n },
  ]);
  assert.deepEqual(steps, [{ spec: 0, args: "0x" }, { spec: 2, args: word(ERC20_QUOTE) }]);
  assert.deepEqual(ponsClaimSteps(launch, [{ asset: zeroAddress, amount: 0n }]), []);
  assert.equal(ponsMoveFees(ETH_LAUNCH, HOOK).to, ponsV3.factory);
  assert.equal(ponsMoveFees(ETH_LAUNCH, HOOK).data!.slice(0, 10), toFunctionSelector("transferCreatorFeeRecipient(address,address)"));
  assert.equal(ponsSetBuyback(ETH_LAUNCH, true).data!.slice(0, 10), toFunctionSelector("setBuybackEnabled(address,bool)"));
});

test("a split needs distinct parts with whole shares adding up to 10,000 basis points", () => {
  const a = "0x00000000000000000000000000000000000000a1" as Address;
  const b = "0x00000000000000000000000000000000000000b2" as Address;
  checkPonsSplit([{ to: a, bps: 6000 }, { to: b, bps: 4000 }]);
  assert.throws(() => checkPonsSplit([]), /1 to 8 parts/);
  assert.throws(() => checkPonsSplit([{ to: a, bps: 6000 }, { to: b, bps: 3000 }]), /9000 basis points/);
  assert.throws(() => checkPonsSplit([{ to: a, bps: 5000 }, { to: a.toUpperCase().replace("0X", "0x") as Address, bps: 5000 }]), /twice/);
  assert.throws(() => checkPonsSplit([{ to: a, bps: 5000.5 }, { to: b, bps: 4999.5 }]), /whole, positive/);
  assert.throws(() => checkPonsSplit([{ to: zeroAddress, bps: 10000 }]), /no address/);
  // Rounded down: one wei over an even split stays in the vault.
  assert.deepEqual(ponsSplitAmounts(parseEther("0.5") + 1n, [{ to: a, bps: 5000 }, { to: b, bps: 5000 }]), [parseEther("0.25"), parseEther("0.25")]);
});

let f: Awaited<ReturnType<typeof startFork>>;
before(async () => {
  f = await startFork();
});
after(() => f?.stop());

let vault: Address;
let keeper: { lease: Address; adapter: Address };
let ownerRoot: Root;
let ownerSigner: RootKeySigner;
const send = async (call: RootCall) => {
  const r = await sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner] }));
  assert.equal(r.success, true);
};
const asFrom = async (from: Address, to: Address, data: Hex, value = 0n) => {
  await f.test.impersonateAccount({ address: from });
  await f.test.setBalance({ address: from, value: (await f.client.getBalance({ address: from })) + parseEther("2") });
  const hash = await f.test.sendUnsignedTransaction({ from, to, data, value });
  const r = await f.client.waitForTransactionReceipt({ hash });
  await f.test.stopImpersonatingAccount({ address: from });
  assert.equal(r.status, "success");
};

test("live launches read as the factory lists them, and anything else is refused", async () => {
  const eth = await ponsLaunch(f.client, ETH_LAUNCH);
  assert.equal(eth.pairToken, zeroAddress);
  assert.equal(eth.hook, HOOK);
  const erc = await ponsLaunch(f.client, ERC20_LAUNCH);
  assert.equal(erc.pairToken, ERC20_QUOTE);
  await assert.rejects(ponsLaunch(f.client, "0x5713DF62cFa2dACe935fc207543817dd6348b567"), /not a Pons v3 launch/);
  // The app and the SDK build the same list, so they name the same adapter.
  assert.equal(await predictCallAdapter(f.client, ponsClaimSpecs(eth)), APP_ADAPTER);
});

test("the creator moves the fees to a vault, and a keeper on a lease claims them into it", async () => {
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 4663_16n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.05") });

  // The move is made from whoever is the recipient at the forked block (0x109092C00Df6B87DC74d1583119C08c3F1E616D2 on 16 Dec 2026).
  const launch = await ponsLaunch(f.client, ETH_LAUNCH);
  const move = ponsMoveFees(ETH_LAUNCH, vault);
  await asFrom(launch.recipient, move.to, move.data!);
  assert.equal((await ponsLaunch(f.client, ETH_LAUNCH)).recipient, vault);
  // The old recipient can no longer move them: the factory's own refusal, read on a fork at block 139304079.
  await assert.rejects(f.client.call({ account: launch.recipient, to: move.to, data: ponsMoveFees(ETH_LAUNCH, launch.recipient).data! }), (e) => revertData(e)?.slice(0, 10) === "0xb9f93944");

  // A credit for the vault, as the hook makes one after a sweep.
  await asFrom(HOOK, ponsV3.feeEscrow, encodeFunctionData({ abi: parseAbi(["function credit(address) payable"]), functionName: "credit", args: [vault] }), parseEther("0.01"));
  const credits = await ponsCredits(f.client, vault, ponsAssets(launch));
  assert.equal(credits[0]!.amount, parseEther("0.01"));

  // The owner sets up the keeper in one root operation: the adapter, a lease and the Gate settings.
  const specs = ponsClaimSpecs(launch);
  const adapter = await predictCallAdapter(f.client, specs);
  const operator = f.accounts[3]!;
  const number = await nextLeaseNumber(f.client, vault, operator.address);
  const chain = await leaseChainFor(f.client, generateLeaseSecret(), { vault, operator: operator.address, number, step: DAY, maxAhead: 7n * DAY, kill: false });
  const { lease, calls } = await leaseSetup(f.client, chain, (await f.client.getBlock()).timestamp + 365n * DAY);
  await send({ kind: "execute", calls: [createCallAdapter(specs), ...calls, ...callAdapterSetup({ actor: lease, adapter, specs, enable: specs.map((_, i) => i) })] });
  assert.deepEqual((await callAdapterInfo(f.client, adapter, vault)).functions.map((x) => x.enabled), [true, true]);
  await renewLease(f.client, f.wallets[0]!, lease, await leaseLinks(f.client, lease, chain, 1));
  keeper = { lease, adapter };

  const steps = ponsClaimSteps(launch, credits);
  assert.deepEqual(steps, [{ spec: 0, args: "0x" }]);
  const ethBefore = await f.client.getBalance({ address: vault });
  await actionReceipt(f.client, await sendActions(f.client, f.wallets[3]!, vault, [actions.call(adapter, steps)], { lease }));
  assert.equal(await f.client.getBalance({ address: vault }), ethBefore + parseEther("0.01"));
  assert.equal(await f.client.readContract({ address: ponsV3.feeEscrow, abi: ponsFeeEscrowAbi, functionName: "balanceOf", args: [vault] }), 0n);

  // The keeper's list holds the claims only: another token's claim, an unknown index and a zero claim go nowhere.
  const refusal = async (step: { spec: number; args: Hex }) => {
    try {
      await simulateActions(f.client, operator.address, vault, [actions.call(adapter, [step])], lease);
      return "ok";
    } catch (e) {
      return mortiseErrorName(e) ?? "reverted";
    }
  };
  assert.equal(await refusal({ spec: 1, args: word(ERC20_QUOTE) }), "ArgNotAllowed");
  assert.equal(await refusal({ spec: 2, args: "0x" }), "UnknownSpec");
  assert.notEqual(await refusal({ spec: 0, args: "0x" }), "ok");
});

test("the root keeps the buyback switch and the recipient", async () => {
  const was = (await ponsLaunch(f.client, ETH_LAUNCH)).buybackEnabled;
  await send({ kind: "execute", calls: [ponsSetBuyback(ETH_LAUNCH, !was)] });
  assert.equal((await ponsLaunch(f.client, ETH_LAUNCH)).buybackEnabled, !was);
  await send({ kind: "execute", calls: [ponsSetBuyback(ETH_LAUNCH, was)] });
  const next = f.accounts[5]!.address;
  await send({ kind: "execute", calls: [ponsMoveFees(ETH_LAUNCH, next)] });
  assert.equal((await ponsLaunch(f.client, ETH_LAUNCH)).recipient, next);
});

test("the owner sets up a split in one root operation, and one keeper call claims and splits by shares", async () => {
  const launch = await ponsLaunch(f.client, ETH_LAUNCH);
  const assets = ponsAssets(launch);
  const caps = [
    { asset: zeroAddress, limit: parseEther("0.3") },
    { asset: ETH_LAUNCH, limit: parseEther("1000") },
  ];
  const setup = await ponsSplitSetup(f.client, { vault, actor: keeper.lease, launch, create: 3, caps });
  assert.equal(setup.children.length, 3);
  // On a Lock v2 vault every call here is a known change: allowed and not tainting.
  assert.deepEqual(reviewLockV2Call(vault, { kind: "execute", calls: setup.calls }), { allowed: true, taints: false });
  await send({ kind: "execute", calls: setup.calls });
  for (const child of setup.children) {
    assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "liveParent", args: [child] }), vault);
  }
  // A second setup finds the next free salts and does not install the module again.
  const again = await ponsSplitSetup(f.client, { vault, actor: keeper.lease, launch, create: 1, existing: setup.children, caps });
  assert.equal(again.children.length, 4);
  assert.ok(!setup.children.includes(again.children[3]!));
  assert.ok(again.calls.every((c) => c.to.toLowerCase() !== vault.toLowerCase()));
  await assert.rejects(ponsSplitSetup(f.client, { vault, actor: keeper.lease, launch, create: 0, existing: [f.accounts[6]!.address], caps }), /not a linked sub-vault/);

  const parts = [
    { to: setup.children[0]!, bps: 5000 },
    { to: setup.children[1]!, bps: 3000 },
    { to: setup.children[2]!, bps: 2000 },
  ];
  // Nothing waits: no actions.
  assert.deepEqual((await ponsSplitRun(f.client, { vault, actor: keeper.lease, adapter: keeper.adapter, launch, parts })).actions, []);

  // A 0.5 ETH credit: the cap left is 0.3, so 0.3 is split and 0.2 stays in the vault.
  await asFrom(HOOK, ponsV3.feeEscrow, encodeFunctionData({ abi: parseAbi(["function credit(address) payable"]), functionName: "credit", args: [vault] }), parseEther("0.5"));
  const run = await ponsSplitRun(f.client, { vault, actor: keeper.lease, adapter: keeper.adapter, launch, parts });
  assert.deepEqual(run.split, [{ asset: zeroAddress, claimed: parseEther("0.5"), split: parseEther("0.3"), amounts: [parseEther("0.15"), parseEther("0.09"), parseEther("0.06")] }]);
  const before = await f.client.getBalance({ address: vault });
  await actionReceipt(f.client, await sendActions(f.client, f.wallets[3]!, vault, run.actions, { lease: keeper.lease }));
  assert.deepEqual(await Promise.all(setup.children.map((c) => f.client.getBalance({ address: c }))), [parseEther("0.15"), parseEther("0.09"), parseEther("0.06")]);
  assert.equal(await f.client.getBalance({ address: vault }), before + parseEther("0.2"));

  // A part that is not a sub-vault of this vault is refused before anything is built.
  await assert.rejects(ponsSplitRun(f.client, { vault, actor: keeper.lease, adapter: keeper.adapter, launch, parts: [{ to: f.accounts[6]!.address, bps: 10000 }] }), /not a linked sub-vault/);
  // An actor without the family adapter is refused too.
  await assert.rejects(ponsSplitRun(f.client, { vault, actor: f.accounts[6]!.address, adapter: keeper.adapter, launch, parts }), /may not use the family transfer adapter/);

  // The window is used up: the next credit is claimed and nothing is split.
  await asFrom(HOOK, ponsV3.feeEscrow, encodeFunctionData({ abi: parseAbi(["function credit(address) payable"]), functionName: "credit", args: [vault] }), parseEther("0.1"));
  const full = await ponsSplitRun(f.client, { vault, actor: keeper.lease, adapter: keeper.adapter, launch, parts });
  assert.equal(full.actions.length, 1);
  assert.equal(full.split[0]!.split, 0n);
});
