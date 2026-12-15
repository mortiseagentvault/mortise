// Aave borrowing and the Aave adapter stay apart on one vault, against the live Kaskad pool on a mainnet fork: no actor
// gets the adapter while the vault owes the pool, has a credit delegation open there or opens a debt in the same
// operation, the vault opens no debt there while an actor has the adapter, a call adapter never borrows, withdraws
// or delegates credit on the pool, and the same holds for calls made for a sub-vault, through the vault's own execute,
// and scheduled on the timelock.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { encodeFunctionData, parseAbi, parseEther, type Address } from "viem";
import {
  aaveV3Exposure,
  aaveV3Pool,
  assertAaveV3Separation,
  buildRootOp,
  callMarket,
  callSpec,
  createCallAdapter,
  createVault,
  ecdsaRootSigner,
  external,
  gate,
  gateAbi,
  mortise,
  encodeRootCall,
  predictCallAdapter,
  sendUserOpDirect,
  subVaults,
  singleKeyRoot,
  timelock,
  type Call,
  type RootCall,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const abi = parseAbi([
  "function deposit() payable",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode)",
  "function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)",
  "function borrow(bytes32 args)",
  "function flashLoan(address receiverAddress, address[] assets, uint256[] amounts, uint256[] interestRateModes, address onBehalfOf, bytes params, uint16 referralCode)",
  "function approveDelegation(address delegatee, uint256 amount)",
  "function getReserveVariableDebtToken(address asset) view returns (address)",
]);

let f: Awaited<ReturnType<typeof startFork>>;
let pool: Address;
before(async () => {
  f = await startFork();
  pool = await aaveV3Pool(f.client);
});
after(() => f?.stop());

const owner = () => f.accounts[1]!;
const agent = () => f.accounts[3]!.address;
const root = () => singleKeyRoot(owner().address);
const op = (vault: Address, call: RootCall) => buildRootOp(f.client, vault, call, { root: root(), signers: [ecdsaRootSigner(0, owner())] });
const send = async (vault: Address, call: RootCall) => {
  const r = await sendUserOpDirect(f.client, f.wallets[0]!, await op(vault, call));
  assert.equal(r.success, true, r.revertReason);
};
const newVault = async (salt: bigint) => {
  const vault = await createVault(f.client, f.wallets[0]!, root(), salt);
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.2") }) });
  return vault;
};
const supplyWeth = (vault: Address, amount: bigint): Call[] => [
  { to: external.weth, value: amount, data: encodeFunctionData({ abi, functionName: "deposit" }) },
  { to: external.weth, value: 0n, data: encodeFunctionData({ abi, functionName: "approve", args: [pool, amount] }) },
  { to: pool, value: 0n, data: encodeFunctionData({ abi, functionName: "supply", args: [external.weth, amount, vault, 0] }) },
];
const borrowUsdg = (vault: Address, amount: bigint): Call => ({
  to: pool,
  value: 0n,
  data: encodeFunctionData({ abi, functionName: "borrow", args: [USDG, amount, 2n, 0, vault] }),
});

test("the Aave adapter's pool is Kaskad's", () => {
  assert.equal(pool.toLowerCase(), "0x91d1d9294a5e735746fa3e68bf88286ca6c485d5");
});

test("no actor gets the Aave adapter while the vault owes the pool, now or scheduled", async () => {
  const vault = await newVault(851n);
  await send(vault, { kind: "execute", calls: [...supplyWeth(vault, parseEther("0.05")), borrowUsdg(vault, 10_000_000n)] });
  const exposure = await aaveV3Exposure(f.client, vault);
  assert.ok(exposure.debtBase > 0n);
  assert.deepEqual(exposure.actors, []);
  const grant = gate.setAdapterAccess(agent(), mortise.aaveV3, true);
  await assert.rejects(op(vault, { kind: "execute", calls: [gate.setAgent(agent(), 0n), grant] }), /has a debt or a credit delegation on the Aave adapter's pool/);
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "execute", calls: [timelock.schedule({ kind: "single", call: grant })] }, mortise.timelock), /has a debt or a credit delegation on the Aave adapter's pool/);
  // The same grant made through the vault's own execute, and made for this vault as another vault's sub-vault.
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "single", call: { to: vault, value: 0n, data: encodeRootCall({ kind: "execute", calls: [grant] }) } }), /has a debt or a credit delegation/);
  await assert.rejects(assertAaveV3Separation(f.client, f.accounts[5]!.address, { kind: "single", call: subVaults.exec(vault, [grant]) }), /vault 0x[0-9a-fA-F]{40} has a debt or a credit delegation/);
  // Other adapters are given as before, and taking the Aave adapter from an actor is signed as before.
  await send(vault, { kind: "execute", calls: [gate.setAdapterAccess(agent(), mortise.weth, true), gate.setAdapterAccess(agent(), mortise.aaveV3, false)] });
});

test("giving the Aave adapter and opening a debt in one operation is refused, even on a vault that owes nothing", async () => {
  const vault = await newVault(855n);
  const grant = gate.setAdapterAccess(agent(), mortise.aaveV3, true);
  const borrow = [...supplyWeth(vault, parseEther("0.05")), borrowUsdg(vault, 10_000_000n)];
  await assert.rejects(op(vault, { kind: "execute", calls: [...borrow, grant] }), /opens a debt on the Aave adapter's pool for vault 0x[0-9a-fA-F]{40} and gives an actor the Aave adapter/);
  await assert.rejects(op(vault, { kind: "execute", calls: [grant, ...borrow] }), /opens a debt on the Aave adapter's pool/);
  // The borrow now and the grant scheduled for later, or the other way round.
  await assert.rejects(op(vault, { kind: "execute", calls: [...borrow, timelock.schedule({ kind: "single", call: grant })] }), /opens a debt on the Aave adapter's pool/);
  await assert.rejects(op(vault, { kind: "execute", calls: [grant, timelock.schedule({ kind: "execute", calls: [borrowUsdg(vault, 1n)] })] }), /opens a debt on the Aave adapter's pool/);
});

test("a credit delegation still open counts as a debt; taken back to zero, it no longer does", async () => {
  const vault = await newVault(853n);
  const debtToken = await f.client.readContract({ address: pool, abi, functionName: "getReserveVariableDebtToken", args: [USDG] });
  const delegation = (amount: bigint): Call => ({ to: debtToken, value: 0n, data: encodeFunctionData({ abi, functionName: "approveDelegation", args: [f.accounts[4]!.address, amount] }) });
  await send(vault, { kind: "execute", calls: [delegation(1_000_000n)] });
  const grant = gate.setAdapterAccess(agent(), mortise.aaveV3, true);
  await assert.rejects(op(vault, { kind: "execute", calls: [grant] }), /has a debt or a credit delegation/);
  // Taking the delegation back is no debt, and once it is zero the adapter may be given.
  await send(vault, { kind: "execute", calls: [delegation(0n)] });
  await send(vault, { kind: "execute", calls: [grant] });
  assert.deepEqual((await aaveV3Exposure(f.client, vault)).actors, [agent()]);
});

test("the vault opens no debt on the pool while an actor has the Aave adapter, until the access is taken away", async () => {
  const vault = await newVault(852n);
  await send(vault, { kind: "execute", calls: [gate.setAdapterAccess(agent(), mortise.aaveV3, true)] });
  const exposure = await aaveV3Exposure(f.client, vault);
  assert.equal(exposure.debtBase, 0n);
  assert.deepEqual(exposure.actors, [agent()]);
  assert.equal(exposure.calls.length, 1);

  // A borrow on the vault's behalf, the pool's packed borrow, and credit delegation from the vault are all refused.
  await assert.rejects(op(vault, { kind: "execute", calls: [...supplyWeth(vault, parseEther("0.05")), borrowUsdg(vault, 10_000_000n)] }), /take that access away first/);
  const packed: Call = { to: pool, value: 0n, data: encodeFunctionData({ abi, functionName: "borrow", args: [`0x${"00".repeat(31)}01`] }) };
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "single", call: packed }), /take that access away first/);
  const debtToken = await f.client.readContract({ address: pool, abi, functionName: "getReserveVariableDebtToken", args: [USDG] });
  const delegate = (at: Address): Call => ({ to: at, value: 0n, data: encodeFunctionData({ abi, functionName: "approveDelegation", args: [agent(), 1n] }) });
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "single", call: delegate(debtToken) }), /take that access away first/);
  // Not a debt for the vault: the same function on another contract, a flash loan repaid in the same call, a borrow
  // for another account.
  await assertAaveV3Separation(f.client, vault, { kind: "single", call: delegate(external.weth) });
  const flash: Call = { to: pool, value: 0n, data: encodeFunctionData({ abi, functionName: "flashLoan", args: [vault, [USDG], [1n], [0n], vault, "0x", 0] }) };
  await assertAaveV3Separation(f.client, vault, { kind: "single", call: flash });
  await assertAaveV3Separation(f.client, vault, { kind: "single", call: borrowUsdg(agent(), 1n) });
  // A flash loan left open as a debt of the vault is a borrow.
  const flashDebt: Call = { to: pool, value: 0n, data: encodeFunctionData({ abi, functionName: "flashLoan", args: [vault, [USDG], [1n], [2n], vault, "0x", 0] }) };
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "single", call: flashDebt }), /take that access away first/);
  // Called as a sub-vault's parent, the calls are read for the sub-vault: here this vault, as another vault's child.
  await assert.rejects(assertAaveV3Separation(f.client, f.accounts[5]!.address, { kind: "single", call: subVaults.exec(vault, [borrowUsdg(vault, 1n)]) }), /an actor of vault/);
  // A borrow scheduled on the timelock is read after the changes the same operation makes at once: with the access
  // taken away first it passes, without it it is refused.
  await assertAaveV3Separation(f.client, vault, { kind: "execute", calls: [...exposure.calls, timelock.schedule({ kind: "execute", calls: [borrowUsdg(vault, 1n)] })] }, mortise.timelock);
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "execute", calls: [timelock.schedule({ kind: "execute", calls: [borrowUsdg(vault, 1n)] })] }, mortise.timelock), /take that access away first/);

  // Taking the access away in the same call lets the borrow through.
  await send(vault, { kind: "execute", calls: [...exposure.calls, ...supplyWeth(vault, parseEther("0.05")), borrowUsdg(vault, 10_000_000n)] });
  const after_ = await aaveV3Exposure(f.client, vault);
  assert.ok(after_.debtBase > 0n);
  assert.deepEqual(after_.actors, []);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, agent(), mortise.aaveV3] }), false);
});

test("a call adapter function that borrows on the pool or reaches the vault's collateral there is not turned on", async () => {
  const vault = await newVault(854n);
  const borrow = callSpec({ target: pool, signature: "borrow(address,uint256,uint256,uint16,address)", rules: [{ arg: 4, check: "Vault" }] });
  const supply = callSpec({ target: pool, signature: "supply(address,uint256,address,uint16)", rules: [{ arg: 2, check: "Vault" }] });
  const collateral = callSpec({ target: pool, signature: "setUserUseReserveAsCollateral(address,bool)" });
  const specs = [supply, borrow, collateral];
  const adapter = await predictCallAdapter(f.client, specs);
  const made = createCallAdapter(specs);
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.sendTransaction({ to: made.to, data: made.data! }) });
  const on = (i: number) => gate.setMarket(adapter, callMarket(i, specs[i]!.target, specs[i]!.selector), true);
  for (const i of [1, 2]) await assert.rejects(op(vault, { kind: "execute", calls: [on(i)] }), /lists a function that opens a debt for the vault or reaches its collateral on the Aave adapter's pool/);
  // Turned on and off again in the same operation, it is judged as the operation leaves it.
  const off = (i: number) => gate.setMarket(adapter, callMarket(i, specs[i]!.target, specs[i]!.selector), false);
  await send(vault, { kind: "execute", calls: [on(1), off(1)] });
  // The supply function alone is turned on, and access to the adapter is given while no kept function is on.
  await send(vault, { kind: "execute", calls: [on(0), gate.setAdapterAccess(agent(), adapter, true)] });
  // A function turned on before this check (here by the vault itself, as an earlier SDK would sign it) stops a borrow
  // until it is turned off, which the same operation may do.
  await f.test.impersonateAccount({ address: vault });
  const set = on(2);
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: vault, to: set.to, data: set.data! }) });
  await f.test.stopImpersonatingAccount({ address: vault });
  const kept = /has a function turned on that opens a debt for the vault or reaches its collateral on the Aave adapter's pool, and Mortise keeps Aave borrowing and the Aave adapter apart on one vault: the Aave adapter is not given to an actor/;
  await assert.rejects(op(vault, { kind: "execute", calls: [gate.setAdapterAccess(agent(), mortise.aaveV3, true)] }), kept);
  // Turning it off later, through the timelock, leaves it on while the actor already holds the adapter.
  await assert.rejects(assertAaveV3Separation(f.client, vault, { kind: "execute", calls: [gate.setAdapterAccess(agent(), mortise.aaveV3, true), timelock.schedule({ kind: "single", call: off(2) })] }, mortise.timelock), kept);
  const loan = [...supplyWeth(vault, parseEther("0.05")), borrowUsdg(vault, 10_000_000n)];
  await assert.rejects(op(vault, { kind: "execute", calls: loan }), /has a function turned on that opens a debt for the vault or reaches its collateral/);
  await send(vault, { kind: "execute", calls: [off(2), ...loan] });
  assert.ok((await aaveV3Exposure(f.client, vault)).debtBase > 0n);
});

