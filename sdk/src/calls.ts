import { encodeAbiParameters, encodeFunctionData, keccak256, maxUint64, type Address, type ContractFunctionArgs, type Hex } from "viem";
import { erc20Abi, gateAbi, pauseGuardAbi, rootValidatorAbi, subVaultsAbi, timelockAbi, x402EscrowAbi } from "./abis.ts";
import { mortise } from "./addresses.ts";
import { encodeRoot, type Root } from "./root.ts";
import { encodeRootCall, MODULE_TYPE, type Call, type RootCall } from "./userop.ts";

const call = (to: Address, data: Hex, value = 0n): Call => ({ to, data, value });

/**
 * Settings of the vault's Gate. Each is a call the vault makes to the Gate, so it goes into a root userOp
 * (or a sub-vault's exec). Rates are raw units of tokenOut per 1e36 raw units of tokenIn.
 */
export const gate = {
  /** `until` is a unix time in seconds; 0 removes the agent, NEVER keeps it. */
  setAgent: (agent: Address, until: bigint) => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setAgent", args: [agent, until] })),
  setAdapterAccess: (actor: Address, adapter: Address, allowed: boolean) =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [actor, adapter, allowed] })),
  setMarket: (adapter: Address, market: Hex, allowed: boolean) =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setMarket", args: [adapter, market, allowed] })),
  /** `limit` in raw units of `token` (address(0) is ETH), per `period` seconds. */
  setCap: (actor: Address, token: Address, limit: bigint, period: bigint) =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setCap", args: [actor, token, limit, period] })),
  setMinRate: (tokenIn: Address, tokenOut: Address, rate: bigint) =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setMinRate", args: [tokenIn, tokenOut, rate] })),
  setOpenMarkets: (actor: Address, adapter: Address, open: boolean) =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setOpenMarkets", args: [actor, adapter, open] })),
  setOpenFloor: (actor: Address, open: boolean) =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setOpenFloor", args: [actor, open] })),
  setModule: (module: Address, enabled: boolean, initState: Hex = "0x") =>
    call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setModule", args: [module, enabled, initState] })),
  setPauser: (pauser: Address) => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "setPauser", args: [pauser] })),
  pause: (vault: Address) => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "pause", args: [vault] })),
  unpause: () => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "unpause" })),
  proposeParent: (parent: Address) => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "proposeParent", args: [parent] })),
  acceptChild: (child: Address) => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "acceptChild", args: [child] })),
  unlink: (child: Address) => call(mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "unlink", args: [child] })),
};

/** An agent that never expires. */
export const NEVER = maxUint64;

/** Rate helper: the least `out` raw units for `in_` raw units, in the Gate's per-1e36 unit, rounded up. */
export function rateOf(amountIn: bigint, minAmountOut: bigint): bigint {
  if (amountIn <= 0n) throw new Error("amountIn must be positive");
  return (minAmountOut * 10n ** 36n + amountIn - 1n) / amountIn;
}

/** The vault's root and its guardians. */
export const root = {
  setRootKey: (next: Root) => call(mortise.rootValidator, encodeFunctionData({ abi: rootValidatorAbi, functionName: "setRootKey", args: [encodeRoot(next)] })),
  /** Guardians who can replace the root after `delay` seconds (7 to 90 days); an empty list removes recovery. */
  setGuardians: (guardians: Address[], threshold: bigint, delay: bigint) =>
    call(mortise.rootValidator, encodeFunctionData({ abi: rootValidatorAbi, functionName: "setGuardians", args: [guardians, threshold, delay] })),
  cancelRecovery: () => call(mortise.rootValidator, encodeFunctionData({ abi: rootValidatorAbi, functionName: "cancelRecovery" })),
  setPaymasterOnly: (required: boolean) =>
    call(mortise.rootValidator, encodeFunctionData({ abi: rootValidatorAbi, functionName: "setPaymasterOnly", args: [required] })),
};

function timelockAt(at: Address) {
  return {
    /** Installs the hook. The root must already be in paymaster-only mode. */
    install: (delay: number, destinations: Address[]): RootCall => ({
      kind: "installModule",
      moduleType: MODULE_TYPE.hook,
      module: at,
      initData: encodeAbiParameters([{ type: "uint32" }, { type: "address[]" }], [delay, destinations]),
    }),
    /** Schedules a root call that the timelock would refuse now; it can run once, after the delay. */
    schedule: (later: RootCall) => call(at, encodeFunctionData({ abi: timelockAbi, functionName: "schedule", args: [encodeRootCall(later)] })),
    cancel: (later: RootCall) => call(at, encodeFunctionData({ abi: timelockAbi, functionName: "cancel", args: [opId(later)] })),
    cancelAll: () => call(at, encodeFunctionData({ abi: timelockAbi, functionName: "cancelAll" })),
    setDelay: (delay: number) => call(at, encodeFunctionData({ abi: timelockAbi, functionName: "setDelay", args: [delay] })),
    setDestination: (destination: Address, allowed: boolean) =>
      call(at, encodeFunctionData({ abi: timelockAbi, functionName: "setDestination", args: [destination, allowed] })),
  };
}

/** The timelock hook of a vault with the ECDSA root validator: install, schedule and settings. */
export const timelock = timelockAt(mortise.timelock);

/** The timelock hook of a quantum-locked vault: the same calls, on the timelock the quantum lock deployed. */
export const quantumTimelock = timelockAt(mortise.quantumTimelock);

/** The timelock hook of a Lock v2 vault: the same calls, on Lock v2's timelock. */
export const lockV2Timelock = timelockAt(mortise.lockV2Timelock);

/** The timelock's id of a root call: the hash of its exact callData. */
export function opId(c: RootCall): Hex {
  return keccak256(encodeRootCall(c));
}

/** Sub-vaults: the parent installs the module once, then creates, runs and sweeps its sub-vaults. */
export const subVaults = {
  install: (): RootCall => ({ kind: "installModule", moduleType: MODULE_TYPE.executor, module: mortise.subVaults, initData: "0x" }),
  create: (parent: Address, salt: bigint) =>
    call(mortise.subVaults, encodeFunctionData({ abi: subVaultsAbi, functionName: "createSubVault", args: [parent, salt] })),
  /** Runs `calls` as the sub-vault. */
  exec: (child: Address, calls: Call[]) =>
    call(
      mortise.subVaults,
      encodeFunctionData({
        abi: subVaultsAbi,
        functionName: "exec",
        args: [
          child,
          encodeAbiParameters(
            [{ type: "tuple[]", components: [{ name: "target", type: "address" }, { name: "value", type: "uint256" }, { name: "callData", type: "bytes" }] }],
            [calls.map((c) => ({ target: c.to, value: c.value ?? 0n, callData: c.data ?? "0x" }))],
          ),
        ],
      }),
    ),
  /** Moves the sub-vault's whole balance of each token (address(0) is ETH) back to the parent. */
  sweep: (child: Address, tokens: Address[]) => call(mortise.subVaults, encodeFunctionData({ abi: subVaultsAbi, functionName: "sweep", args: [child, tokens] })),
};

/** Message signing (ERC-1271 with ERC-7739): installed as validator and as static fallback for eip712Domain. */
export const signer = {
  installValidator: (): RootCall => ({ kind: "installModule", moduleType: MODULE_TYPE.validator, module: mortise.signer, initData: "0x" }),
  /** Safe7579 fallback init data: selector, call type static (0xfe), then the module's own init data. */
  installFallback: (): RootCall => ({
    kind: "installModule",
    moduleType: MODULE_TYPE.fallback,
    module: mortise.signer,
    initData: encodeAbiParameters([{ type: "bytes4" }, { type: "bytes1" }, { type: "bytes" }], ["0x84b0196e", "0xfe", "0x"]),
  }),
};

/**
 * The circuit breaker. The vault makes it its pauser with gate.setPauser(mortise.pauseGuard), then names watchers and
 * price trips (root calls). Watchers call pause, and anyone calls trip once a fresh price leaves its bounds; those two
 * are plain transactions. Unpausing stays with the root (gate.unpause).
 */
export const pauseGuard = {
  setWatcher: (wallet: Address, allowed: boolean) =>
    call(mortise.pauseGuard, encodeFunctionData({ abi: pauseGuardAbi, functionName: "setWatcher", args: [wallet, allowed] })),
  /** Bounds are USD prices with 18 decimals; max 0 means no upper bound. Replaces the vault's trips. */
  setTrips: (trips: ContractFunctionArgs<typeof pauseGuardAbi, "nonpayable", "setTrips">[0]) =>
    call(mortise.pauseGuard, encodeFunctionData({ abi: pauseGuardAbi, functionName: "setTrips", args: [trips] })),
  pause: (vault: Address) => call(mortise.pauseGuard, encodeFunctionData({ abi: pauseGuardAbi, functionName: "pause", args: [vault] })),
  trip: (vault: Address, index: bigint) => call(mortise.pauseGuard, encodeFunctionData({ abi: pauseGuardAbi, functionName: "trip", args: [vault, index] })),
};

/** An x402 payment the server never collected goes back to the vault after its deadline; anyone may send this. */
export const x402Escrow = {
  reclaim: (nonce: Hex) => call(mortise.x402Escrow, encodeFunctionData({ abi: x402EscrowAbi, functionName: "reclaim", args: [nonce] })),
};

/** Moving funds out of the vault. */
export const funds = {
  sendEth: (to: Address, amount: bigint): Call => ({ to, value: amount, data: "0x" }),
  sendToken: (token: Address, to: Address, amount: bigint) => call(token, encodeFunctionData({ abi: erc20Abi, functionName: "transfer", args: [to, amount] })),
};
