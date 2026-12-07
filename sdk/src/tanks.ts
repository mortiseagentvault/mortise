import {
  encodeFunctionData,
  pad,
  toFunctionSelector,
  toHex,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { gasTankAbi, gasTanksAbi, quantumLockAbi } from "./abis.ts";
import { lockSets, mortise, type LockSet } from "./addresses.ts";
import { lockSetOf } from "./lockV2.ts";
import { encodeRootCall, type Call, type PaymasterFields, type RootCall, type UserOperation } from "./userop.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

const DAY = 86_400n;
/** Paymaster verification limit of a tank, as sent in the K42 live proof and accepted by Alchemy's bundler. */
export const TANK_VERIFICATION_GAS = 180_000n;
/** A tank pays only until the end of the UTC day the operation names; operations are not signed closer to it. */
export const TANK_DAY_MARGIN = 300n;

/**
 * Each quantum lock has its own gas tanks: a vault's tank lives in the tanks of the lock it has installed. Functions
 * that take a vault find its lock set when `set` is not given; calls built without a client take it explicitly, and
 * default to the first lock's.
 */
const tanksOf = (set: LockSet) => ({ address: set.gasTanks, abi: gasTanksAbi }) as const;
const setFor = async (client: PublicClient, vault: Address, set?: LockSet) => set ?? (await lockSetOf(client, vault));

/** The vault's tank address, whether or not it exists yet. */
export async function tankAddress(client: PublicClient, vault: Address, set?: LockSet): Promise<Address> {
  return client.readContract({ ...tanksOf(await setFor(client, vault, set)), functionName: "tankAddress", args: [vault] });
}

/** One look at a vault's gas tank: its ETH, limits, today's spending and whether it pays now. */
export async function tankStatus(client: PublicClient, vault: Address, set?: LockSet) {
  const ls = await setFor(client, vault, set);
  const T = tanksOf(ls);
  const [t, halted, block] = await Promise.all([
    client.readContract({ ...T, functionName: "tankOf", args: [vault] }),
    client.readContract({ ...T, functionName: "isHalted", args: [vault] }),
    client.getBlock(),
  ]);
  const today = Number(block.timestamp / DAY);
  if (t.tank === "0x0000000000000000000000000000000000000000") return { exists: false as const, vault, today, lockVersion: ls.version };
  const deposit = await client.readContract({ address: t.tank, abi: gasTankAbi, functionName: "balance" });
  const spentToday = t.day === today ? t.spent : 0n;
  return {
    exists: true as const,
    vault,
    lockVersion: ls.version,
    tanks: ls.gasTanks,
    tank: t.tank,
    deposit,
    perOpCap: t.perOpCap,
    dailyCap: t.dailyCap,
    spentToday,
    leftToday: t.dailyCap > spentToday ? t.dailyCap - spentToday : 0n,
    frozen: t.frozen,
    /** Paused at the Gate or a quantum recovery pending: anyone may freeze or empty the tank. */
    halted,
    today,
    secondsLeftToday: Number(DAY - (block.timestamp % DAY)),
  };
}

/** Creates the vault's tank; anyone may send it. It pays nothing until the vault sets its limits. */
export async function createTank(client: PublicClient, wallet: Wallet, vault: Address, set?: LockSet): Promise<Address> {
  const ls = await setFor(client, vault, set);
  const tank = await tankAddress(client, vault, ls);
  const { request } = await client.simulateContract({ ...tanksOf(ls), account: wallet.account, functionName: "createTank", args: [vault] });
  await mustSucceed(client, await wallet.writeContract(request), "createTank");
  return tank;
}

/**
 * Puts ETH in the vault's tank with a plain transfer; anyone may send it, and it is how a tank emptied by a guardian
 * or pauser is refilled, so a paymaster-only vault is never left without a way to pay.
 */
export async function fillTank(client: PublicClient, wallet: Wallet, vault: Address, amount: bigint, set?: LockSet): Promise<Hex> {
  const t = await client.readContract({ ...tanksOf(await setFor(client, vault, set)), functionName: "tankOf", args: [vault] });
  const code = t.tank === "0x0000000000000000000000000000000000000000" ? undefined : await client.getCode({ address: t.tank });
  if (!code || code === "0x") throw new Error(`vault ${vault} has no tank yet; create it first`);
  const hash = await wallet.sendTransaction({ to: t.tank, value: amount });
  await mustSucceed(client, hash, "fillTank");
  return hash;
}

/** A guardian, the Gate pauser (or anyone while the vault is halted) freezes the tank: it then pays only the way back. */
export async function freezeTank(client: PublicClient, wallet: Wallet, vault: Address, set?: LockSet): Promise<Hex> {
  return send(client, wallet, "freeze", vault, set);
}

/** As freezeTank, and sends all of the tank's ETH back to the vault. */
export async function emptyTank(client: PublicClient, wallet: Wallet, vault: Address, set?: LockSet): Promise<Hex> {
  return send(client, wallet, "emptyTank", vault, set);
}

async function send(client: PublicClient, wallet: Wallet, functionName: "freeze" | "emptyTank", vault: Address, set?: LockSet): Promise<Hex> {
  const { request } = await client.simulateContract({ ...tanksOf(await setFor(client, vault, set)), account: wallet.account, functionName, args: [vault] });
  const hash = await wallet.writeContract(request);
  await mustSucceed(client, hash, functionName);
  return hash;
}

async function mustSucceed(client: PublicClient, hash: Hex, what: string) {
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(`${what} reverted in ${hash}`);
}

/**
 * The vault's own tank settings, as calls for its root operations; pass the vault's lock set (lockSetOf) for a Lock v2
 * vault. With a timelock, setLimits and unfreeze wait for the delay like any root action; freeze, emptyTank and
 * transfer to the vault or a registered destination do not.
 */
export const tank = {
  setLimits: (perOpCap: bigint, dailyCap: bigint, set: LockSet = lockSets.v1): Call => ({
    to: set.gasTanks,
    data: encodeFunctionData({ abi: gasTanksAbi, functionName: "setLimits", args: [perOpCap, dailyCap] }),
  }),
  unfreeze: (set: LockSet = lockSets.v1): Call => ({ to: set.gasTanks, data: encodeFunctionData({ abi: gasTanksAbi, functionName: "unfreeze" }) }),
  freeze: (vault: Address, set: LockSet = lockSets.v1): Call => ({ to: set.gasTanks, data: encodeFunctionData({ abi: gasTanksAbi, functionName: "freeze", args: [vault] }) }),
  emptyTank: (vault: Address, set: LockSet = lockSets.v1): Call => ({ to: set.gasTanks, data: encodeFunctionData({ abi: gasTanksAbi, functionName: "emptyTank", args: [vault] }) }),
  /** Sends `amount` of the tank to the vault or one of its timelock's registered destinations. */
  transfer: (tankAddr: Address, to: Address, amount: bigint): Call => ({
    to: tankAddr,
    data: encodeFunctionData({ abi: gasTankAbi, functionName: "transfer", args: [to, amount] }),
  }),
};

/**
 * One call as a root call a frozen tank still pays for, if it is one: unfreeze, Gate.unpause, the tank's transfer,
 * the timelocks' schedule, cancel or cancelAll, cancelRecovery or setGuardians on the vault's root. Value 0, single mode.
 */
export function wayBack(call: Call): RootCall {
  if ((call.value ?? 0n) !== 0n) throw new Error("a way-back call carries no value");
  return { kind: "single", call };
}

const same = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();
const selector = (d: Hex | undefined) => (d && d.length >= 10 ? d.slice(0, 10).toLowerCase() : "0x");
const WAY_BACK = {
  unfreeze: toFunctionSelector("unfreeze()"),
  transfer: toFunctionSelector("transfer(address,uint256)"),
  unpause: toFunctionSelector("unpause()"),
  schedule: toFunctionSelector("schedule(bytes)"),
  cancel: toFunctionSelector("cancel(bytes32)"),
  cancelAll: toFunctionSelector("cancelAll()"),
  cancelRecovery: toFunctionSelector("cancelRecovery()"),
  setGuardians: toFunctionSelector("setGuardians(address[],uint256,uint256)"),
};

/** Whether the tank counts this root call as a way out of a freeze; mirrors MortiseGasTank._isWayBack. */
export function isWayBack(c: RootCall, tankAddr: Address, set: LockSet = lockSets.v1): boolean {
  if (c.kind !== "single" || (c.call.value ?? 0n) !== 0n) return false;
  const data = c.call.data ?? "0x";
  const sel = selector(data);
  const to = c.call.to;
  const only4 = data.length === 10;
  if (same(to, set.gasTanks)) return only4 && sel === WAY_BACK.unfreeze;
  if (same(to, tankAddr)) return sel === WAY_BACK.transfer;
  if (same(to, mortise.gate)) return only4 && sel === WAY_BACK.unpause;
  if (same(to, mortise.timelock) || same(to, set.timelock)) return sel === WAY_BACK.schedule || sel === WAY_BACK.cancel || sel === WAY_BACK.cancelAll;
  if (same(to, mortise.rootValidator) || same(to, set.lock)) return (only4 && sel === WAY_BACK.cancelRecovery) || sel === WAY_BACK.setGuardians;
  return false;
}

export interface TankPaymasterOptions {
  /** Refuse when fewer seconds than this are left in the UTC day (default 300): the tank's day ends the op's validity. */
  dayMargin?: bigint;
}

/**
 * The paymaster for RootOpOptions.paymaster that makes the vault's tank pay: paymasterAndData is the tank, its
 * verification limit, a postOp limit of 0 (it has no postOp) and the UTC day. Before the op is signed it checks what
 * the tank would refuse (no tank, frozen or a quantum recovery pending unless the call is a way back, the op's
 * maximum cost over the per-operation cap, over what is left of today's cap or over the tank's ETH) and that the day
 * has more than `dayMargin` left, so a refused op never costs a signature.
 */
export function tankPaymaster(client: PublicClient, vault: Address, o: TankPaymasterOptions & { set?: LockSet } = {}) {
  return async (op: UserOperation, phase: { stub: boolean }): Promise<PaymasterFields> => {
    const ls = await setFor(client, vault, o.set);
    const st = await tankStatus(client, vault, ls);
    if (!st.exists) throw new Error(`vault ${vault} has no gas tank`);
    const fields: PaymasterFields = {
      paymaster: st.tank,
      paymasterVerificationGasLimit: TANK_VERIFICATION_GAS,
      paymasterPostOpGasLimit: 0n,
      paymasterData: pad(toHex(st.today), { size: 4 }),
    };
    if (phase.stub) return fields;
    if (BigInt(st.secondsLeftToday) <= (o.dayMargin ?? TANK_DAY_MARGIN)) throw new Error(`the UTC day ends in under ${o.dayMargin ?? TANK_DAY_MARGIN} seconds and the tank pays only within the day; sign after midnight UTC`);
    const back = isWayBackCallData(op.callData, st.tank, ls);
    if (!back && st.frozen) throw new Error("the tank is frozen: it pays only the way back (unfreeze, unpause, its transfer, timelock schedules, cancelRecovery, setGuardians)");
    if (!back && (await client.readContract({ address: ls.lock, abi: quantumLockAbi, functionName: "hasPendingRecovery", args: [vault] }))) {
      throw new Error("a recovery of the vault's quantum lock is pending: the tank pays only the way back");
    }
    const maxCost = (op.verificationGasLimit + op.callGasLimit + TANK_VERIFICATION_GAS + op.preVerificationGas) * op.maxFeePerGas;
    if (maxCost > st.perOpCap) throw new Error(`the op may cost up to ${maxCost} wei, over the tank's per-operation cap of ${st.perOpCap}`);
    if (maxCost > st.leftToday) throw new Error(`the op may cost up to ${maxCost} wei and ${st.leftToday} wei is left of today's cap`);
    if (maxCost > st.deposit) throw new Error(`the op may cost up to ${maxCost} wei and the tank holds ${st.deposit}; fill it with fillTank`);
    return fields;
  };
}

function isWayBackCallData(callData: Hex, tankAddr: Address, set: LockSet): boolean {
  // Only the shape wayBack builds: execute in single mode, one call without value.
  if (selector(callData) !== "0xe9ae5c53" || callData.slice(10, 74) !== "0".repeat(64)) return false;
  const lenAt = 10 + 64 * 2;
  const len = Number(BigInt(`0x${callData.slice(lenAt, lenAt + 64)}`));
  const packed = `0x${callData.slice(lenAt + 64, lenAt + 64 + len * 2)}` as Hex;
  if (len < 56) return false;
  const call: Call = { to: `0x${packed.slice(2, 42)}`, value: BigInt(`0x${packed.slice(42, 106)}`), data: `0x${packed.slice(106)}` };
  return isWayBack({ kind: "single", call }, tankAddr, set) && encodeRootCall({ kind: "single", call }) === callData;
}
