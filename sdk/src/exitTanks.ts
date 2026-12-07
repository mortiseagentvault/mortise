import {
  encodeFunctionData,
  pad,
  parseEther,
  toHex,
  zeroAddress,
  zeroHash,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { exitTankAbi, exitTanksAbi, quantumLockAbi, rootValidatorAbi, timelockAbi } from "./abis.ts";
import { external, lockSets, mortise, type LockSet } from "./addresses.ts";
import { lockSetOf } from "./lockV2.ts";
import { TANK_DAY_MARGIN } from "./tanks.ts";
import { encodeRootCall, packUserOp, type Call, type PaymasterFields, type RootCall, type UserOperation } from "./userop.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

const DAY = 86_400n;
/**
 * The least paymaster verification limit an exit tank is sent with, as in the stage 11 live proof and accepted by
 * Alchemy's bundler. A larger operation gets more, measured before it is signed (exitTankPaymaster).
 */
export const EXIT_TANK_VERIFICATION_GAS = 180_000n;
/**
 * Small default limits for an exit tank: enough for a few exits a day. A stolen root key can spend at most this much
 * of the tank on gas, so the limits are kept low; raise them only with a reason.
 */
export const EXIT_TANK_DEFAULT_PER_OP = parseEther("0.0005");
export const EXIT_TANK_DEFAULT_DAILY = parseEther("0.002");

/** Each quantum lock has its own exit tanks, like its gas tanks: functions that take a vault find its lock set. */
const exitTanksOf = (set: LockSet) => ({ address: set.exitTanks, abi: exitTanksAbi }) as const;
const setFor = async (client: PublicClient, vault: Address, set?: LockSet) => set ?? (await lockSetOf(client, vault));

/** The vault's exit tank address, whether or not it exists yet. */
export async function exitTankAddress(client: PublicClient, vault: Address, set?: LockSet): Promise<Address> {
  return client.readContract({ ...exitTanksOf(await setFor(client, vault, set)), functionName: "tankAddress", args: [vault] });
}

/** One look at a vault's exit tank: its ETH, limits and today's spending. Nobody can freeze or empty it. */
export async function exitTankStatus(client: PublicClient, vault: Address, set?: LockSet) {
  const ls = await setFor(client, vault, set);
  const [t, block] = await Promise.all([client.readContract({ ...exitTanksOf(ls), functionName: "tankOf", args: [vault] }), client.getBlock()]);
  const today = Number(block.timestamp / DAY);
  if (t.tank === zeroAddress) return { exists: false as const, vault, today, lockVersion: ls.version };
  const deposit = await client.readContract({ address: t.tank, abi: exitTankAbi, functionName: "balance" });
  const spentToday = t.day === today ? t.spent : 0n;
  return {
    exists: true as const,
    vault,
    lockVersion: ls.version,
    exitTanks: ls.exitTanks,
    tank: t.tank,
    deposit,
    perOpCap: t.perOpCap,
    dailyCap: t.dailyCap,
    spentToday,
    leftToday: t.dailyCap > spentToday ? t.dailyCap - spentToday : 0n,
    today,
    secondsLeftToday: Number(DAY - (block.timestamp % DAY)),
  };
}

async function mustSucceed(client: PublicClient, hash: Hex, what: string): Promise<Hex> {
  if ((await client.waitForTransactionReceipt({ hash })).status !== "success") throw new Error(`${what} reverted in ${hash}`);
  return hash;
}

/** Creates the vault's exit tank (anyone may). It pays nothing until the vault sets its limits (exitTank.setLimits). */
export async function createExitTank(client: PublicClient, wallet: Wallet, vault: Address, set?: LockSet): Promise<Address> {
  const ls = await setFor(client, vault, set);
  const tank = await exitTankAddress(client, vault, ls);
  const { request } = await client.simulateContract({ ...exitTanksOf(ls), account: wallet.account, functionName: "createTank", args: [vault] });
  await mustSucceed(client, await wallet.writeContract(request), "createTank");
  return tank;
}

/** Puts ETH in the vault's exit tank with a plain transfer; anyone may, also while the vault is paused. */
export async function fillExitTank(client: PublicClient, wallet: Wallet, vault: Address, amount: bigint, set?: LockSet): Promise<Hex> {
  const st = await exitTankStatus(client, vault, set);
  if (!st.exists) throw new Error(`vault ${vault} has no exit tank yet; create it first`);
  return mustSucceed(client, await wallet.sendTransaction({ to: st.tank, value: amount }), "fillExitTank");
}

/**
 * Copies whether `destination` is registered in the vault's timelock to the exit tanks (anyone may send it). Run it for
 * every destination after the timelock is installed or installed again: a reinstall starts the timelock's
 * destinations from its new list, and the exit tank keeps its old copy until this runs.
 */
export async function syncExitDestination(client: PublicClient, wallet: Wallet, vault: Address, destination: Address, set?: LockSet): Promise<Hex> {
  const { request } = await client.simulateContract({ ...exitTanksOf(await setFor(client, vault, set)), account: wallet.account, functionName: "syncDestination", args: [vault, destination] });
  return mustSucceed(client, await wallet.writeContract(request), "syncDestination");
}

/** Whether the exit tank's copy and the vault's timelock agree on `destination`. */
export async function exitDestinationInSync(client: PublicClient, vault: Address, destination: Address, timelockAddress: Address, set?: LockSet): Promise<boolean> {
  const X = exitTanksOf(await setFor(client, vault, set));
  const [copy, live] = await Promise.all([
    client.readContract({ ...X, functionName: "isDestination", args: [vault, destination] }),
    client.readContract({ address: timelockAddress, abi: timelockAbi, functionName: "isDestination", args: [vault, destination] }),
  ]);
  return copy === live;
}

const timelockCall = (at: Address, data: Hex): Call => ({ to: at, value: 0n, data });

/**
 * The vault's own exit tank settings and the calls the exit tank pays for, for its root operations. Pass the vault's
 * lock set (lockSetOf) for a Lock v2 vault; the first lock's is the default.
 */
export const exitTank = {
  /** The tank's limits (defaults are small). Under a timelock it waits for the delay like any root action. */
  setLimits: (perOpCap: bigint = EXIT_TANK_DEFAULT_PER_OP, dailyCap: bigint = EXIT_TANK_DEFAULT_DAILY, set: LockSet = lockSets.v1): Call => ({
    to: set.exitTanks,
    value: 0n,
    data: encodeFunctionData({ abi: exitTanksAbi, functionName: "setLimits", args: [perOpCap, dailyCap] }),
  }),
  /** Sends `amount` of the tank back to the vault; its ETH goes nowhere else. */
  withdraw: (tankAddr: Address, amount: bigint): Call => ({ to: tankAddr, value: 0n, data: encodeFunctionData({ abi: exitTankAbi, functionName: "withdraw", args: [amount] }) }),
  /**
   * A timelock destination change with the exit tank's copy in the same operation: adding and removing destinations
   * are both scheduled, and the copy runs right after the change when the operation runs.
   */
  setDestination: (timelockAddress: Address, vault: Address, destination: Address, allowed: boolean, set: LockSet = lockSets.v1): Call[] => [
    timelockCall(timelockAddress, encodeFunctionData({ abi: timelockAbi, functionName: "setDestination", args: [destination, allowed] })),
    { to: set.exitTanks, value: 0n, data: encodeFunctionData({ abi: exitTanksAbi, functionName: "syncDestination", args: [vault, destination] }) },
  ],
  /**
   * Removing every guardian, the one form the exit tank pays for, on the vault's root: its quantum lock when
   * `underLock` (a vault born locked or moved under the lock; `set` names which lock), else the root validator. It
   * ends a recovery that a guardian keeps approving. Under a timelock, schedule it (exitTank.scheduleResume).
   */
  removeGuardians: (underLock: boolean, set: LockSet = lockSets.v1): Call =>
    underLock
      ? { to: set.lock, value: 0n, data: encodeFunctionData({ abi: quantumLockAbi, functionName: "setGuardians", args: [[], 0n, 0n] }) }
      : { to: mortise.rootValidator, value: 0n, data: encodeFunctionData({ abi: rootValidatorAbi, functionName: "setGuardians", args: [[], 0n, 0n] }) },
  /**
   * Schedules, on the vault's timelock, an operation that only ends a pause or a recovery (unpause, unfreeze,
   * cancelRecovery, removing the guardians, the watcher or the pauser): the exit tank pays to schedule it, and to run
   * it once ready. Returns the call that schedules it and the root call to send when it is ready.
   */
  scheduleResume: (timelockAddress: Address, calls: Call[]): { schedule: RootCall; run: RootCall } => {
    if (calls.length === 0) throw new Error("nothing to resume");
    const run: RootCall = calls.length === 1 ? { kind: "single", call: calls[0]! } : { kind: "execute", calls };
    return { schedule: { kind: "single", call: timelockCall(timelockAddress, encodeFunctionData({ abi: timelockAbi, functionName: "schedule", args: [encodeRootCall(run)] })) }, run };
  },
};

/** Whether the vault's exit tank pays for this root call, apart from its limits (the tank's own check). */
export async function isExitCall(client: PublicClient, vault: Address, call: RootCall, set?: LockSet): Promise<boolean> {
  const t = await client.readContract({ ...exitTanksOf(await setFor(client, vault, set)), functionName: "tankOf", args: [vault] });
  if (t.tank === zeroAddress) throw new Error(`vault ${vault} has no exit tank yet; create it first`);
  return client.readContract({ address: t.tank, abi: exitTankAbi, functionName: "isExit", args: [encodeRootCall(call)] });
}

/**
 * The paymaster for RootOpOptions.paymaster that makes the vault's exit tank pay. Before the op is signed it asks the
 * tank whether the op is a way out (the tank's own isExit), sizes the tank's verification limit to the op, and checks
 * the op's maximum cost against the per-operation cap, what is left of today's cap and the tank's ETH, and that the
 * UTC day has more than `dayMargin` seconds left, so an op the tank would refuse never costs a signature.
 */
export function exitTankPaymaster(client: PublicClient, vault: Address, o: { dayMargin?: bigint; set?: LockSet } = {}) {
  const margin = o.dayMargin ?? TANK_DAY_MARGIN;
  return async (op: UserOperation, phase: { stub: boolean }): Promise<PaymasterFields> => {
    if (op.sender.toLowerCase() !== vault.toLowerCase()) throw new Error(`the exit tank of ${vault} pays only that vault's operations, not ${op.sender}'s`);
    const st = await exitTankStatus(client, vault, o.set);
    if (!st.exists) throw new Error(`vault ${vault} has no exit tank`);
    const fields: PaymasterFields = {
      paymaster: st.tank,
      paymasterVerificationGasLimit: EXIT_TANK_VERIFICATION_GAS,
      paymasterPostOpGasLimit: 0n,
      paymasterData: pad(toHex(st.today), { size: 4 }),
    };
    if (phase.stub) return fields;
    if (BigInt(st.secondsLeftToday) <= margin) throw new Error(`the UTC day ends in under ${margin} seconds and the exit tank pays only within the day; sign after midnight UTC`);
    if (!(await client.readContract({ address: st.tank, abi: exitTankAbi, functionName: "isExit", args: [op.callData] }))) {
      throw new Error("the exit tank pays only the way out: withdrawals to registered destinations, pausing or taking access away, sweeping a sub-vault, cancelling schedules, and ending a pause or a recovery");
    }
    const check = (maxCost: bigint) => {
      if (maxCost > st.perOpCap) throw new Error(`the op may cost up to ${maxCost} wei, over the exit tank's per-operation cap of ${st.perOpCap}`);
      if (maxCost > st.leftToday) throw new Error(`the op may cost up to ${maxCost} wei and ${st.leftToday} wei is left of the exit tank's cap today`);
      if (maxCost > st.deposit) throw new Error(`the op may cost up to ${maxCost} wei and the exit tank holds ${st.deposit}; fill it with fillExitTank`);
    };
    const costWith = (limit: bigint) => (op.verificationGasLimit + op.callGasLimit + limit + op.preVerificationGas) * op.maxFeePerGas;
    check(costWith(EXIT_TANK_VERIFICATION_GAS));
    // The tank's check reads every call of the op, so a large exit needs more than the fixed limit, never less.
    // Through a bundler the op already holds the bundler's estimate (applyBundlerGas), which the bundler accepts;
    // without one, the check is measured as the EntryPoint calls it, on the op as it will be sent.
    let limit = op.paymasterVerificationGasLimit;
    if (limit === undefined) {
      // An estimate counts more than the check itself (the transaction's base and data gas, and on this rollup the
      // L1 part), so the limit errs high: the caps below are then checked against a cost above the real one.
      const used = await client
        .estimateGas({
          account: external.entryPoint,
          to: st.tank,
          data: encodeFunctionData({
            abi: exitTankAbi,
            functionName: "validatePaymasterUserOp",
            args: [packUserOp({ ...op, ...fields }), zeroHash, costWith(EXIT_TANK_VERIFICATION_GAS)],
          }),
        })
        .catch((err: unknown) => {
          throw Object.assign(new Error("the dry run of the exit tank's check failed (the tank refused the operation, or the RPC failed); nothing was signed"), { cause: err });
        });
      limit = (used * 6n) / 5n;
    }
    if (limit > EXIT_TANK_VERIFICATION_GAS) {
      fields.paymasterVerificationGasLimit = limit;
      check(costWith(limit));
    }
    return fields;
  };
}
