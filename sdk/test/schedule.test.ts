// Reading what a root call schedules on the timelock, with no chain: root calls decode back to what was encoded,
// a scheduled uninstallModule of a module type outside 1 to 4 is refused at any depth the SDK reads, the Aave
// separation check reads nothing for a call that grants nothing and opens no debt, and nested calls it cannot read
// are not signed.
import assert from "node:assert/strict";
import { test } from "node:test";
import { encodeFunctionData, parseAbi, type Address, type PublicClient } from "viem";
import {
  accountAbi,
  assertAaveV3Separation,
  assertScheduledUninstallTypes,
  decodeRootCall,
  encodeRootCall,
  funds,
  gate,
  mortise,
  scheduledRootCalls,
  subVaults,
  subVaultsAbi,
  timelock,
  type Call,
  type RootCall,
} from "@mortiseagentvault/sdk";

const vault: Address = "0x1111111111111111111111111111111111111111";
const to: Address = "0x2222222222222222222222222222222222222222";
const hook = mortise.timelock;
const odd = (t: bigint) => encodeFunctionData({ abi: accountAbi, functionName: "uninstallModule", args: [t, mortise.gate, "0x"] });
const uninstall = (t: bigint): RootCall => ({ kind: "uninstallModule", moduleType: t, module: mortise.gate, deInitData: "0x" });

test("a root call decodes back to what was encoded", () => {
  const calls: RootCall[] = [
    { kind: "single", call: { to, value: 5n, data: "0x1234" } },
    { kind: "single", call: { to, value: 0n, data: "0x" } },
    { kind: "execute", calls: [funds.sendEth(to, 1n), gate.setAgent(to, 0n)] },
    { kind: "installModule", moduleType: 2n, module: mortise.gate, initData: "0xab" },
    uninstall(2n),
  ];
  for (const c of calls) assert.equal(encodeRootCall(decodeRootCall(encodeRootCall(c))), encodeRootCall(c));
  // execute with another call type, such as delegatecall (0xff), is not a root call this SDK reads.
  const delegate = encodeFunctionData({ abi: accountAbi, functionName: "execute", args: [`0xff${"00".repeat(31)}`, "0x"] });
  assert.throws(() => decodeRootCall(delegate), /call type 0xff/);
  assert.throws(() => decodeRootCall("0x12345678"));
});

test("a scheduled uninstallModule of a module type outside 1 to 4 is refused, on its own, inside an execute or one schedule down", () => {
  const sched = (later: RootCall): RootCall => ({ kind: "execute", calls: [timelock.schedule(later)] });
  assert.throws(() => assertScheduledUninstallTypes(vault, sched(uninstall(8n)), hook), /module type 8/);
  assert.throws(() => assertScheduledUninstallTypes(vault, sched({ kind: "single", call: { to: vault, data: odd(0n) } }), hook), /module type 0/);
  assert.throws(() => assertScheduledUninstallTypes(vault, sched({ kind: "execute", calls: [funds.sendEth(to, 1n), { to: vault, data: odd(9n) }] }), hook), /module type 9/);
  assert.throws(() => assertScheduledUninstallTypes(vault, { kind: "single", call: timelock.schedule(sched(uninstall(8n))) }, hook), /module type 8/);
  // Module types 1 to 4 pass, and so does an uninstall aimed at another contract than the vault.
  assert.doesNotThrow(() => assertScheduledUninstallTypes(vault, sched(uninstall(2n)), hook));
  assert.doesNotThrow(() => assertScheduledUninstallTypes(vault, sched({ kind: "single", call: { to, data: odd(9n) } }), hook));
  // A schedule on one of Mortise's timelocks is read even when the vault has no hook yet, as one operation can
  // install the timelock and schedule on it; a schedule call to any other address is not a timelock's.
  const installAndSchedule: RootCall = { kind: "execute", calls: [{ to: vault, data: encodeRootCall(timelock.install(86_400, [to])) }, timelock.schedule(uninstall(8n))] };
  assert.throws(() => assertScheduledUninstallTypes(vault, installAndSchedule, "0x0000000000000000000000000000000000000000"), /schedules on the timelock what is not signed: uninstallModule with module type 8/);
  for (const at of [mortise.quantumTimelock, mortise.lockV2Timelock]) {
    const other: RootCall = { kind: "single", call: { to: at, data: timelock.schedule(uninstall(9n)).data } };
    assert.throws(() => assertScheduledUninstallTypes(vault, other, "0x0000000000000000000000000000000000000000"), /module type 9/);
  }
  const elsewhere: RootCall = { kind: "single", call: { to, data: timelock.schedule(uninstall(8n)).data } };
  assert.doesNotThrow(() => assertScheduledUninstallTypes(vault, elsewhere, "0x0000000000000000000000000000000000000000"));
  assert.doesNotThrow(() => assertScheduledUninstallTypes(vault, elsewhere, hook));
});

test("scheduled data the SDK cannot read, or schedules nested too deep, are refused only when strict", () => {
  const junk: RootCall = { kind: "single", call: { to: hook, data: encodeFunctionData({ abi: [{ type: "function", name: "schedule", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" }], args: ["0xdeadbeef"] }) } };
  assert.throws(() => assertScheduledUninstallTypes(vault, junk, hook), /not an installModule, an uninstallModule or an execute with a single or batch call/);
  assert.deepEqual(scheduledRootCalls(junk, hook, { strict: false }), []);
  const deep: RootCall = { kind: "single", call: timelock.schedule({ kind: "single", call: timelock.schedule({ kind: "single", call: timelock.schedule(uninstall(2n)) }) }) };
  assert.throws(() => scheduledRootCalls(deep, hook, { strict: true }), /more than two deep/);
  assert.equal(scheduledRootCalls(deep, hook, { strict: false }).length, 2);
});

test("the Aave separation check reads nothing for a call that grants no Aave access, opens no debt and turns on no call adapter", async () => {
  const offline = new Proxy({}, { get: () => () => Promise.reject(new Error("read")) }) as unknown as PublicClient;
  const plain: RootCall = { kind: "execute", calls: [funds.sendEth(to, 1n), gate.setAdapterAccess(to, mortise.weth, true), timelock.schedule({ kind: "execute", calls: [gate.setAgent(to, 0n)] })] };
  await assertAaveV3Separation(offline, vault, plain, hook);
  await assertAaveV3Separation(offline, vault, uninstall(2n));
  // Taking access away and setting a credit delegation to zero read nothing, so they are signed while the chain does
  // not answer; so is a grant taken back in the same operation.
  const revoke = gate.setAdapterAccess(to, mortise.aaveV3, false);
  const zero = { to, value: 0n, data: encodeFunctionData({ abi: parseAbi(["function approveDelegation(address,uint256)"]), functionName: "approveDelegation", args: [to, 0n] }) };
  await assertAaveV3Separation(offline, vault, { kind: "execute", calls: [revoke, zero, timelock.schedule({ kind: "single", call: revoke })] }, hook);
  await assertAaveV3Separation(offline, vault, { kind: "execute", calls: [gate.setAdapterAccess(to, mortise.aaveV3, true), revoke] });
  // Giving the Aave adapter does read the chain.
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: gate.setAdapterAccess(to, mortise.aaveV3, true) }), /read/);
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: timelock.schedule({ kind: "single", call: gate.setAdapterAccess(to, mortise.aaveV3, true) }) }, hook), /read/);
});

test("nested calls the Aave check cannot read are not signed", async () => {
  const offline = new Proxy({}, { get: () => () => Promise.reject(new Error("read")) }) as unknown as PublicClient;
  const grant = gate.setAdapterAccess(to, mortise.aaveV3, true);
  const self = (calls: Call[]): Call => ({ to: vault, value: 0n, data: encodeRootCall({ kind: "execute", calls }) });
  // Three levels of the vault's own execute are read (and the grant inside reads the chain); a fourth is refused.
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: self([self([self([grant])])]) }), /read/);
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: self([self([self([self([grant])])])]) }), /more than three deep/);
  // The vault's own execute in delegatecall mode, and a sub-vault batch that does not decode.
  const delegate: Call = { to: vault, value: 0n, data: encodeFunctionData({ abi: accountAbi, functionName: "execute", args: [`0xff${"00".repeat(31)}`, "0x"] }) };
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: delegate }), /mode other than a single or a batch call/);
  const badSub: Call = { to: mortise.subVaults, value: 0n, data: encodeFunctionData({ abi: subVaultsAbi, functionName: "exec", args: [to, "0x1234"] }) };
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: badSub }), /do not decode as a batch/);
  // Scheduled data that is not a root call, and a schedule found inside the vault's own execute.
  const junk: Call = { to: mortise.timelock, value: 0n, data: encodeFunctionData({ abi: [{ type: "function", name: "schedule", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" }], args: ["0xdeadbeef"] }) };
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: junk }), /not an installModule/);
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: self([timelock.schedule({ kind: "single", call: grant })]) }), /read/);
  // A call through the vault's Safe module or transaction path, even one that only enables a module.
  const enable: Call = { to: vault, value: 0n, data: encodeFunctionData({ abi: parseAbi(["function enableModule(address)"]), functionName: "enableModule", args: [vault] }) };
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: enable }), /Safe module or transaction path/);
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: self([enable]) }), /Safe module or transaction path/);
  // The same function aimed at another contract is that contract's.
  await assertAaveV3Separation(offline, vault, { kind: "single", call: { ...enable, to } });
  // Calls for a sub-vault are read for it: a grant there reads the chain too.
  await assert.rejects(assertAaveV3Separation(offline, vault, { kind: "single", call: subVaults.exec(to, [grant]) }), /read/);
  await assertAaveV3Separation(offline, vault, { kind: "single", call: subVaults.exec(to, [funds.sendEth(vault, 1n)]) });
});

