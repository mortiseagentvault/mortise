// The review checks against the live Gate on a mainnet fork: a keeper that removing the agent alone does not stop, cut
// off with agentCutOff under the timelock with no schedule; access to the retired adapters found and taken away; a V2
// lease whose modules stay on; and the delay and cap warnings.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";
import { parseEther, type Address, type Hex } from "viem";
import {
  ETH,
  actions,
  agentCutOff,
  buildRootOp,
  capChangeWarning,
  checkLease,
  checkRecoveryDelay,
  RootCallError,
  createVault,
  encodeRootCall,
  ecdsaRootSigner,
  erc20Abi,
  external,
  gate,
  gateAbi,
  generateLeaseSecret,
  leaseChain,
  leaseSetup,
  leaseStatus,
  markets,
  moduleState,
  mortise,
  root as rootCalls,
  mortiseErrorName,
  recoveryDelayRisk,
  retiredAccess,
  sendUserOpDirect,
  simulateRootCall,
  singleKeyRoot,
  timelock,
  triggerModule,
  type Root,
  type RootCall,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

const DAY = 86_400n;

test("a recovery delay must outlast the timelock's, and a cap's new period resets what was used", () => {
  assert.equal(recoveryDelayRisk(14n * DAY, 7n * DAY), undefined);
  assert.equal(recoveryDelayRisk(7n * DAY, 0n), undefined);
  assert.match(recoveryDelayRisk(7n * DAY, 7n * DAY)!, /at least 691200 s/);
  assert.match(recoveryDelayRisk(7n * DAY + 1n, 7n * DAY)!, /shorter than the timelock/);
  assert.throws(() => checkRecoveryDelay(7n * DAY, 10n * DAY), /shorter than the timelock/);
  checkRecoveryDelay(8n * DAY, 7n * DAY);
  checkRecoveryDelay(7n * DAY + 3600n, 7n * DAY, 3600n);
  assert.throws(() => checkRecoveryDelay(7n * DAY + 3599n, 7n * DAY, 3600n), /at least 608400 s/);
  assert.equal(capChangeWarning({ limit: 10n, used: 4n, period: DAY }, { limit: 5n, period: DAY }), undefined);
  assert.equal(capChangeWarning({ limit: 10n, used: 0n, period: DAY }, { limit: 5n, period: 2n * DAY }), undefined);
  assert.match(capChangeWarning({ limit: 10n, used: 4n, period: DAY }, { limit: 5n, period: 2n * DAY })!, /resets the 4 already used/);
});

let f: Awaited<ReturnType<typeof startFork>>;
before(async () => {
  f = await startFork();
});
after(() => f?.stop());

let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;
type Sponsor = () => Promise<{ paymaster: Address; paymasterVerificationGasLimit: bigint; paymasterPostOpGasLimit: bigint; paymasterData: Hex }>;
let sponsor: Sponsor | undefined;
const send = async (call: RootCall) => {
  const r = await sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner], ...(sponsor ? { paymaster: sponsor } : {}) }));
  assert.equal(r.success, true, r.revertReason);
};

/** Puts `vault` under the timelock (one day): paymaster-only mode first, with a test sponsor that pays for it alone. */
async function underTimelock() {
  const artifact = JSON.parse(readFileSync(new URL("../../out/SponsorPaymaster.sol/SponsorPaymaster.json", import.meta.url), "utf8"));
  const hash = await f.wallets[0]!.deployContract({ abi: artifact.abi, bytecode: artifact.bytecode.object, args: [vault] });
  const paymaster = (await f.client.waitForTransactionReceipt({ hash })).contractAddress!;
  await f.wallets[0]!.writeContract({
    address: external.entryPoint,
    abi: [{ type: "function", name: "depositTo", inputs: [{ type: "address" }], outputs: [], stateMutability: "payable" }],
    functionName: "depositTo",
    args: [paymaster],
    value: parseEther("0.05"),
  });
  await send({ kind: "execute", calls: [rootCalls.setPaymasterOnly(true)] });
  sponsor = async () => ({ paymaster, paymasterVerificationGasLimit: 100_000n, paymasterPostOpGasLimit: 0n, paymasterData: "0x" });
  await send(timelock.install(86_400, [f.accounts[1]!.address]));
}
const read = <F extends "canUse" | "hasOpenFloor" | "isModule" | "isAgent">(functionName: F, args: readonly unknown[]) =>
  f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName, args: args as never });

test("agentCutOff stops a keeper that Gate.setAgent(agent, 0) alone leaves able to trigger its module", async () => {
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 811n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.1") });
  const from = await f.client.getBlockNumber();
  const keeper = f.wallets[3]!;
  const agent = keeper.account.address;
  const now = (await f.client.getBlock()).timestamp;
  const state = await moduleState.dca(f.client, { action: actions.weth({ wrap: true, amount: parseEther("0.0001") }), keeper: agent, interval: 60n, firstAt: now, runs: 5 });
  await send({
    kind: "execute",
    calls: [
      gate.setAgent(agent, now + DAY),
      gate.setAdapterAccess(agent, mortise.sushi, true),
      gate.setAdapterAccess(agent, mortise.oneInch, true),
      gate.setAdapterAccess(agent, mortise.weth, true),
      gate.setOpenFloor(agent, true),
      gate.setModule(mortise.dca, true, state),
      gate.setAdapterAccess(mortise.dca, mortise.weth, true),
      gate.setMarket(mortise.weth, markets.weth(), true),
      gate.setCap(mortise.dca, ETH, parseEther("0.001"), DAY),
    ],
  });

  // From here on, a widening change waits for a schedule; every call below runs at once.
  await underTimelock();
  await assert.rejects(
    simulateRootCall(f.client, vault, encodeRootCall({ kind: "execute", calls: [gate.setAgent(agent, now + 2n * DAY)] })),
    (e) => e instanceof RootCallError && e.source === "hook" && mortiseErrorName(e) === "NotScheduled",
  );

  const retired = await retiredAccess(f.client, vault, { fromBlock: from });
  assert.deepEqual(
    retired.access.map((a) => [a.name, a.actor, a.adapter]),
    [
      ["sushi", agent, mortise.sushi],
      ["oneInch", agent, mortise.oneInch],
    ],
  );

  // Removing the agent stops execute, but the Gate's trigger checks no agent: the keeper still runs the module.
  await send({ kind: "execute", calls: [gate.setAgent(agent, 0n)] });
  assert.equal(await read("isAgent", [vault, agent]), false);
  const wethOf = () => f.client.readContract({ address: external.weth, abi: erc20Abi, functionName: "balanceOf", args: [vault] });
  const before = await wethOf();
  await triggerModule(f.client, keeper, vault, mortise.dca);
  assert.equal((await wethOf()) - before, parseEther("0.0001"));

  const cut = await agentCutOff(f.client, vault, agent, { fromBlock: from });
  assert.deepEqual(new Set(cut.adapters), new Set([mortise.sushi, mortise.oneInch, mortise.weth]));
  assert.deepEqual(cut.modulesOff, [mortise.dca]);
  assert.deepEqual(cut.unread, []);
  // Already removed as an agent: three access calls, the open floor and the module.
  assert.equal(cut.calls.length, 5);
  await send({ kind: "execute", calls: cut.calls });
  for (const a of [mortise.sushi, mortise.oneInch, mortise.weth]) assert.equal(await read("canUse", [vault, agent, a]), false);
  assert.equal(await read("hasOpenFloor", [vault, agent]), false);
  assert.equal(await read("isModule", [vault, mortise.dca]), false);
  await f.test.increaseTime({ seconds: 61 });
  await f.test.mine({ blocks: 1 });
  await assert.rejects(triggerModule(f.client, keeper, vault, mortise.dca), (e) => mortiseErrorName(e) === "NotModule");

  assert.deepEqual((await retiredAccess(f.client, vault, { fromBlock: from })).access, []);
  assert.deepEqual((await agentCutOff(f.client, vault, agent, { fromBlock: from })).calls, []);
});

test("a lease of the first factory reads as version 1, a chain made for the other factory is named, and a V2 lease's module stays on", async () => {
  sponsor = undefined;
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 812n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.1") });
  const operator = f.accounts[4]!.address;
  const secret = generateLeaseSecret();
  const terms = { vault, operator, number: 1n, step: 3600n, maxAhead: 3600n, kill: true };
  const v1 = leaseChain(secret, terms, { chainId: 4663, factory: mortise.agentLeases });
  const { lease, calls } = await leaseSetup(f.client, v1, (await f.client.getBlock()).timestamp + DAY);
  await send({ kind: "execute", calls });
  assert.equal((await leaseStatus(f.client, lease, v1)).version, 1);
  await checkLease(f.client, lease, v1);
  const v2 = leaseChain(secret, terms, { chainId: 4663 });
  assert.equal(v2.factory, mortise.agentLeasesV2);
  await assert.rejects(checkLease(f.client, lease, v2), new RegExp(`made by ${mortise.agentLeases}`));
  // The V2 lease of the same terms is another contract, at another address.
  const second = await leaseSetup(f.client, v2, (await f.client.getBlock()).timestamp + DAY);
  assert.notEqual(second.lease, lease);
  await send({ kind: "execute", calls: second.calls });
  assert.equal((await leaseStatus(f.client, second.lease, v2)).version, 2);

  // The V2 lease keeps a module: it triggers only while the Gate names it, so the cut-off leaves the module on.
  const now = (await f.client.getBlock()).timestamp;
  const state = await moduleState.dca(f.client, { action: actions.weth({ wrap: true, amount: parseEther("0.0001") }), keeper: second.lease, interval: 60n, firstAt: now, runs: 5 });
  await send({ kind: "execute", calls: [gate.setModule(mortise.dca, true, state), gate.setAdapterAccess(second.lease, mortise.weth, true)] });
  const cutV2 = await agentCutOff(f.client, vault, second.lease);
  assert.deepEqual(cutV2.modulesOff, []);
  assert.deepEqual(cutV2.adapters, [mortise.weth]);
  assert.equal(cutV2.calls.length, 2);
  await send({ kind: "execute", calls: cutV2.calls });
  assert.equal(await read("isAgent", [vault, second.lease]), false);
  assert.equal(await read("isModule", [vault, mortise.dca]), true);
  // The first-factory lease keeping the same kind of module would have it turned off.
  const stateV1 = await moduleState.dca(f.client, { action: actions.weth({ wrap: true, amount: parseEther("0.0001") }), keeper: lease, interval: 60n, firstAt: now, runs: 5 });
  await send({ kind: "execute", calls: [gate.setModule(mortise.dca, false, "0x"), gate.setModule(mortise.dca, true, stateV1)] });
  assert.deepEqual((await agentCutOff(f.client, vault, lease)).modulesOff, [mortise.dca]);
});
