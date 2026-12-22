import {
  decodeAbiParameters,
  decodeFunctionData,
  encodeFunctionData,
  getAddress,
  isAddressEqual,
  keccak256,
  parseAbi,
  toFunctionSelector,
  zeroAddress,
  type AbiParameter,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { agentLeaseV2Abi, automationAbi, callAdapterFactoryV2Abi, compoundAbi, gateAbi, rebalanceAbi, subVaultsAbi } from "./abis.ts";
import { CALL_ADAPTER_V2_RESERVED, callAdapterInfo, callAdapterVersion, type CallAdapterFunction } from "./callAdapter.ts";
import { deployBlock, mortise, retiredAdapters } from "./addresses.ts";
import { isMortiseLease } from "./lease.ts";
import { QUANTUM_AGENT_CODE_HASHES } from "./quantumAgent.ts";
import { contractSaidNo } from "./reverted.ts";
import { decodeRootCall, readSchedule, timelocksOf, type Call, type RootCall } from "./userop.ts";

/**
 * Checks of a vault's settings that the contracts allow but an owner should know about, and the calls that tighten
 * them. Every call here only takes access away, so under the timelock it runs at once.
 */

const gateCall = (data: Hex): Call => ({ to: mortise.gate, value: 0n, data });

/** Reads Gate events of one kind in chunks the RPC accepts. */
async function gateLogs<N extends "AdapterAccessSet" | "ModuleSet" | "MarketSet">(client: PublicClient, name: N, args: Record<string, Address>, fromBlock: bigint) {
  const event = gateAbi.find((x) => x.type === "event" && x.name === name) as Extract<(typeof gateAbi)[number], { type: "event"; name: N }>;
  const head = await client.getBlockNumber({ cacheTime: 0 });
  const out = [];
  let step = 500_000n;
  for (let start = fromBlock; start <= head; ) {
    const end = start + step - 1n > head ? head : start + step - 1n;
    try {
      out.push(...(await client.getLogs({ address: mortise.gate, event, args: args as never, fromBlock: start, toBlock: end })));
      start = end + 1n;
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
    }
  }
  return { logs: out, head };
}

/** Time the owner keeps, by default, to notice a recovery request and schedule cancelRecovery: one day. */
export const RECOVERY_NOTICE = 86_400n;

/**
 * Whether the owner can still stop a guardian recovery: under the timelock, the owner's cancelRecovery is scheduled
 * and waits the timelock's delay, so the recovery delay must cover that delay plus `notice`, the time the owner needs
 * to see the request and schedule the cancel (RECOVERY_NOTICE by default). Returns why the pair is unsafe, or undefined.
 */
export function recoveryDelayRisk(recoveryDelay: bigint, timelockDelay: bigint, notice = RECOVERY_NOTICE): string | undefined {
  if (timelockDelay === 0n || recoveryDelay === 0n || recoveryDelay >= timelockDelay + notice) return undefined;
  return `the recovery delay (${recoveryDelay} s) is shorter than the timelock's delay (${timelockDelay} s) plus ${notice} s to notice a request and schedule cancelRecovery; set a recovery delay of at least ${timelockDelay + notice} s`;
}

/** Throws when a recovery delay would not outlast the vault's timelock delay with room to act (see recoveryDelayRisk). */
export function checkRecoveryDelay(recoveryDelay: bigint, timelockDelay: bigint, notice = RECOVERY_NOTICE): void {
  const risk = recoveryDelayRisk(recoveryDelay, timelockDelay, notice);
  if (risk) throw new Error(risk);
}

/**
 * What a cap change does to the amount used in the current window. Gate.setCap with another period starts a fresh
 * window, so an actor that spent its limit can spend a whole new limit at once, even when the new cap is smaller.
 * Returns a warning for that case, or undefined; to tighten a cap, lower the limit and keep the period.
 */
export function capChangeWarning(current: { limit: bigint; used: bigint; period: bigint }, next: { limit: bigint; period: bigint }): string | undefined {
  if (current.period === 0n || current.period === next.period || current.used === 0n) return undefined;
  return `changing the period from ${current.period} s to ${next.period} s resets the ${current.used} already used in this window, so the actor may spend up to ${next.limit} again at once; to tighten, lower the limit and keep the period`;
}

/**
 * Actors of `vault` that may still use a retired adapter (retiredAdapters: the Sushi adapter and the first 1inch
 * adapter), with the calls that take that access away.
 */
export async function retiredAccess(client: PublicClient, vault: Address, o: { fromBlock?: bigint } = {}) {
  const found: { actor: Address; adapter: Address; name: keyof typeof retiredAdapters }[] = [];
  for (const [name, adapter] of Object.entries(retiredAdapters) as [keyof typeof retiredAdapters, Address][]) {
    const { logs, head } = await gateLogs(client, "AdapterAccessSet", { vault, adapter }, o.fromBlock ?? deployBlock);
    const actors = new Map<string, Address>();
    for (const l of logs) if (l.args.actor) actors.set(l.args.actor.toLowerCase(), getAddress(l.args.actor));
    for (const actor of actors.values()) {
      const can = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, actor, adapter], blockNumber: head });
      if (can) found.push({ actor, adapter: getAddress(adapter), name });
    }
  }
  const calls = found.map((f) => gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [f.actor, f.adapter, false] })));
  return { access: found, calls };
}

const taskList = (abi: readonly unknown[], fn: string) => {
  const item = (abi as { type: string; name?: string; inputs?: AbiParameter[] }[]).find((x) => x.type === "function" && x.name === fn)!;
  return item.inputs!.slice(0, 1);
};

const dcaPlan: AbiParameter[] = [
  {
    type: "tuple",
    components: [
      { name: "action", type: "tuple", components: [{ name: "adapter", type: "address" }, { name: "data", type: "bytes" }] },
      { name: "keeper", type: "address" },
      { name: "interval", type: "uint64" },
      { name: "nextAt", type: "uint64" },
      { name: "runsLeft", type: "uint32" },
    ],
  },
];

/** Whether `agent` is a lease of MortiseAgentLeaseFactoryV2 that acts for `vault`. */
async function isLeaseV2Of(client: PublicClient, agent: Address, vault: Address): Promise<boolean> {
  if (!(await isMortiseLease(client, agent, { factory: mortise.agentLeasesV2 }))) return false;
  const v = await client.readContract({ address: agent, abi: agentLeaseV2Abi, functionName: "VAULT" });
  return isAddressEqual(v, vault);
}

/** The keepers a catalog module's state names, or undefined for a module the SDK cannot read. */
function keepersOf(module: Address, state: Hex): Address[] | undefined {
  if (state === "0x") return [];
  const list = (params: readonly AbiParameter[]) => (decodeAbiParameters(params, state)[0] as { keeper: Address }[]).map((x) => x.keeper);
  if (isAddressEqual(module, mortise.automation)) return list(taskList(automationAbi, "encodeTasks"));
  if (isAddressEqual(module, mortise.compound)) return list(taskList(compoundAbi, "encodePositions"));
  if (isAddressEqual(module, mortise.rebalance)) return list(taskList(rebalanceAbi, "encodePairs"));
  if (isAddressEqual(module, mortise.dca)) return [(decodeAbiParameters(dcaPlan, state)[0] as { keeper: Address }).keeper];
  return undefined;
}

/**
 * Every call that cuts `agent` off from `vault` at once: removes it as an agent, takes away its adapter access and
 * open floor, and turns off each module it keeps. Module triggers are authorised by the module's own keeper list, so
 * turning the module off is what ends a keeper's runs; a MortiseAgentLeaseV2 of this vault checks the Gate's agent
 * list on every trigger, so its modules stay on. Turning a module off drops its tasks; setting it up again without
 * this keeper is a widening step, scheduled under the timelock. `unread` lists enabled modules whose state the SDK
 * cannot read: check their keepers yourself.
 */
export async function agentCutOff(client: PublicClient, vault: Address, agent: Address, o: { fromBlock?: bigint } = {}) {
  const from = o.fromBlock ?? deployBlock;
  const calls: Call[] = [];
  const [named, until, openFloor] = await Promise.all([
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isAgent", args: [vault, agent] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, agent] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "hasOpenFloor", args: [vault, agent] }),
  ]);
  if (named || until !== 0n) calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAgent", args: [agent, 0n] })));
  const access = await gateLogs(client, "AdapterAccessSet", { vault, actor: agent }, from);
  const adapters = new Map<string, Address>();
  for (const l of access.logs) if (l.args.adapter) adapters.set(l.args.adapter.toLowerCase(), getAddress(l.args.adapter));
  const removed: Address[] = [];
  for (const adapter of adapters.values()) {
    if (await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, agent, adapter], blockNumber: access.head })) {
      calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [agent, adapter, false] })));
      removed.push(adapter);
    }
  }
  if (openFloor) calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setOpenFloor", args: [agent, false] })));
  // A V2 lease of this vault triggers only while the Gate names it, so removing it as an agent already ends its runs.
  if (await isLeaseV2Of(client, agent, vault)) return { calls, adapters: removed, modulesOff: [] as Address[], unread: [] as Address[] };
  const set = await gateLogs(client, "ModuleSet", { vault }, from);
  const modules = new Map<string, Address>();
  for (const l of set.logs) if (l.args.module) modules.set(l.args.module.toLowerCase(), getAddress(l.args.module));
  const turnedOff: Address[] = [];
  const unread: Address[] = [];
  for (const module of modules.values()) {
    const on = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isModule", args: [vault, module], blockNumber: set.head });
    if (!on) continue;
    const state = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "moduleState", args: [vault, module], blockNumber: set.head });
    const keepers = keepersOf(module, state);
    if (!keepers) {
      unread.push(module);
      continue;
    }
    if (keepers.some((k) => isAddressEqual(k, agent))) {
      calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setModule", args: [module, false, "0x"] })));
      turnedOff.push(module);
    }
  }
  return { calls, adapters: removed, modulesOff: turnedOff, unread };
}

/** The Aave v3 calls the separation check reads: the adapter's pool, a vault's account, and what opens a debt. */
const aaveAbi = parseAbi([
  "function POOL() view returns (address)",
  "function getUserAccountData(address user) view returns (uint256 totalCollateralBase, uint256 totalDebtBase, uint256 availableBorrowsBase, uint256 currentLiquidationThreshold, uint256 ltv, uint256 healthFactor)",
  "function getReservesList() view returns (address[])",
  "function getReserveVariableDebtToken(address asset) view returns (address)",
  "function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)",
  "function borrow(bytes32 args)",
  "function flashLoan(address receiverAddress, address[] assets, uint256[] amounts, uint256[] interestRateModes, address onBehalfOf, bytes params, uint16 referralCode)",
  "function approveDelegation(address delegatee, uint256 amount)",
  "function borrowAllowance(address fromUser, address toUser) view returns (uint256)",
  "event BorrowAllowanceDelegated(address indexed fromUser, address indexed toUser, address indexed asset, uint256 amount)",
]);
const sig = (s: string) => toFunctionSelector(s).toLowerCase();
const AAVE = {
  borrow: sig("borrow(address,uint256,uint256,uint16,address)"),
  borrowL2: sig("borrow(bytes32)"),
  flashLoan: sig("flashLoan(address,address[],uint256[],uint256[],address,bytes,uint16)"),
  approveDelegation: sig("approveDelegation(address,uint256)"),
};
const BORROWING = new Set([AAVE.borrow, AAVE.borrowL2, AAVE.flashLoan, AAVE.approveDelegation]);
/**
 * Pool functions a call adapter does not run: they open a debt for the vault, or reach the collateral behind one by
 * withdrawing it, taking it out of collateral or changing the efficiency mode.
 */
const AAVE_POOL_KEPT = new Set([
  AAVE.borrow,
  AAVE.borrowL2,
  AAVE.flashLoan,
  sig("withdraw(address,uint256,address)"),
  sig("withdraw(bytes32)"),
  sig("setUserUseReserveAsCollateral(address,bool)"),
  sig("setUserUseReserveAsCollateral(bytes32)"),
  sig("setUserEMode(uint8)"),
]);
const GATE = { setAdapterAccess: sig("setAdapterAccess(address,address,bool)"), setMarket: sig("setMarket(address,bytes32,bool)") };
const SUB_EXEC = sig("exec(address,bytes)");
const SELF_EXECUTE = sig("execute(bytes32,bytes)");
/** The vault's Safe paths that run calls without its own execute: a module it enables, a Safe transaction, an executor. */
const SAFE_PATHS = new Set([
  sig("enableModule(address)"),
  sig("execTransactionFromModule(address,uint256,bytes,uint8)"),
  sig("execTransactionFromModuleReturnData(address,uint256,bytes,uint8)"),
  sig("execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)"),
  sig("executeFromExecutor(bytes32,bytes)"),
]);
const sel = (data: Hex | undefined) => (data && data.length >= 10 ? data.slice(0, 10).toLowerCase() : "");
/** The arguments of a call, or undefined when its data does not decode: such a call reverts where it lands. */
function argsOf<T>(abi: readonly unknown[], data: Hex): T | undefined {
  try {
    return decodeFunctionData({ abi: abi as never, data }).args as T;
  } catch {
    return undefined;
  }
}
const MORTISE_CONTRACTS = new Set(Object.values(mortise).map((a) => a.toLowerCase()));

/** The Aave v3 pool behind Mortise's Aave adapter (Kaskad on Robinhood Chain). */
export function aaveV3Pool(client: PublicClient): Promise<Address> {
  return client.readContract({ address: mortise.aaveV3, abi: aaveAbi, functionName: "POOL" });
}

/**
 * How `vault` stands with the Aave adapter: its debt and health factor on the adapter's pool, and the actors that
 * may use the adapter, with the calls that take that access away.
 */
export async function aaveV3Exposure(client: PublicClient, vault: Address, o: { fromBlock?: bigint } = {}) {
  const pool = await aaveV3Pool(client);
  const account = await client.readContract({ address: pool, abi: aaveAbi, functionName: "getUserAccountData", args: [vault] });
  const actors = await aaveV3Actors(client, vault, o.fromBlock);
  const calls = actors.map((actor) => gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [actor, mortise.aaveV3, false] })));
  return { pool, debtBase: account[1], healthFactor: account[5], actors, calls };
}

async function aaveV3Actors(client: PublicClient, vault: Address, fromBlock = deployBlock): Promise<Address[]> {
  const { logs, head } = await gateLogs(client, "AdapterAccessSet", { vault, adapter: mortise.aaveV3 }, fromBlock);
  const seen = new Map<string, Address>();
  for (const l of logs) if (l.args.actor) seen.set(l.args.actor.toLowerCase(), getAddress(l.args.actor));
  const actors: Address[] = [];
  for (const actor of seen.values()) {
    if (await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, actor, mortise.aaveV3], blockNumber: head })) actors.push(actor);
  }
  return actors;
}

/**
 * Whether `vault` gave credit delegation on one of the pool's debt tokens that someone can still borrow on. The
 * delegations come from the tokens' logs, read in ranges of 100,000 blocks a few at a time.
 */
async function hasOpenDelegation(client: PublicClient, vault: Address, pool: Address): Promise<boolean> {
  const assets = await client.readContract({ address: pool, abi: aaveAbi, functionName: "getReservesList" });
  const tokens = await Promise.all(assets.map((asset) => client.readContract({ address: pool, abi: aaveAbi, functionName: "getReserveVariableDebtToken", args: [asset] })));
  const event = aaveAbi.find((x) => x.type === "event" && x.name === "BorrowAllowanceDelegated")!;
  const head = await client.getBlockNumber({ cacheTime: 0 });
  const ranges: [bigint, bigint][] = [];
  for (let start = deployBlock; start <= head; start += 100_000n) ranges.push([start, start + 99_999n > head ? head : start + 99_999n]);
  // A range the RPC refuses is read again in four parts, down to 1,000 blocks.
  const logs = (fromBlock: bigint, toBlock: bigint) => client.getLogs({ address: tokens, event, args: { fromUser: vault }, fromBlock, toBlock });
  const read = async (fromBlock: bigint, toBlock: bigint): Promise<Awaited<ReturnType<typeof logs>>> => {
    try {
      return await logs(fromBlock, toBlock);
    } catch (err) {
      const span = toBlock - fromBlock + 1n;
      if (span <= 1_000n) throw err;
      const step = (span + 3n) / 4n;
      const parts = [];
      for (let a = fromBlock; a <= toBlock; a += step) parts.push(await read(a, a + step - 1n > toBlock ? toBlock : a + step - 1n));
      return parts.flat();
    }
  };
  const pairs = new Map<string, { token: Address; delegatee: Address }>();
  for (let i = 0; i < ranges.length; i += 6) {
    const batch = await Promise.all(ranges.slice(i, i + 6).map(([fromBlock, toBlock]) => read(fromBlock, toBlock)));
    for (const l of batch.flat()) if (l.args.toUser) pairs.set(`${l.address.toLowerCase()}:${l.args.toUser.toLowerCase()}`, { token: getAddress(l.address), delegatee: getAddress(l.args.toUser) });
  }
  for (const p of pairs.values()) {
    if ((await client.readContract({ address: p.token, abi: aaveAbi, functionName: "borrowAllowance", args: [vault, p.delegatee], blockNumber: head })) > 0n) return true;
  }
  return false;
}

/** The calls a root call makes when it runs: its own, not what it schedules. */
const topCalls = (c: RootCall): Call[] => (c.kind === "single" ? [c.call] : c.kind === "execute" ? c.calls : []);
const EXECUTION = [{ type: "tuple[]", components: [{ name: "target", type: "address" }, { name: "value", type: "uint256" }, { name: "callData", type: "bytes" }] }] as const;

/**
 * The calls of one run, by the vault they act for: the vault's own, those it makes through its own execute, and
 * those it runs as a sub-vault through MortiseSubVaults.exec, at most three levels down. A nested call that does not
 * decode, a deeper one, the vault's own execute in another mode (such as delegatecall), or a call through the vault's
 * Safe module or transaction path is not signed.
 */
function callsByVault(vault: Address, calls: Call[]): { vault: Address; calls: Call[] }[] {
  const out = new Map<string, { vault: Address; calls: Call[] }>();
  const add = (v: Address, list: Call[], depth: number) => {
    const entry = out.get(v.toLowerCase()) ?? { vault: v, calls: [] };
    out.set(v.toLowerCase(), entry);
    for (const x of list) {
      const s = sel(x.data);
      const sub = isAddressEqual(x.to, mortise.subVaults) && s === SUB_EXEC;
      const self = isAddressEqual(x.to, v) && s === SELF_EXECUTE;
      if (isAddressEqual(x.to, v) && SAFE_PATHS.has(s)) {
        throw new Error("the call runs calls through the vault's Safe module or transaction path; a root operation runs them through the vault's execute, so it is not signed");
      }
      if (!sub && !self) {
        entry.calls.push(x);
        continue;
      }
      if (depth >= 3) throw new Error("the call nests sub-vault calls or the vault's own execute more than three deep; it is not signed");
      if (sub) {
        let child: Address;
        let inner: Call[];
        try {
          const [c, packed] = decodeFunctionData({ abi: subVaultsAbi, data: x.data! }).args as readonly [Address, Hex];
          child = c;
          inner = decodeAbiParameters(EXECUTION, packed)[0].map((e) => ({ to: e.target, value: e.value, data: e.callData }));
        } catch {
          throw new Error("the call runs a sub-vault with calls that do not decode as a batch; it is not signed");
        }
        add(child, inner, depth + 1);
      } else {
        let inner: RootCall;
        try {
          inner = decodeRootCall(x.data!);
        } catch {
          throw new Error("the call runs the vault's own execute in a mode other than a single or a batch call; it is not signed");
        }
        add(v, topCalls(inner), depth + 1);
      }
    }
  };
  add(vault, calls, 0);
  return [...out.values()];
}

const SEPARATE = "Mortise keeps Aave borrowing and the Aave adapter apart on one vault";

/**
 * Keeps Aave borrowing and the Aave adapter apart on one vault. A root call is not signed when it gives an actor the
 * Aave adapter while the vault owes the adapter's pool, has a credit delegation open there, opens a debt there in the
 * same operation or has a call adapter function on that opens a debt for the vault or reaches its collateral there;
 * when it opens such a debt (a borrow on the vault's behalf, a flash loan left open as a debt, or credit delegation
 * from the vault) while an actor may use the adapter or such a call adapter function is on; or when it turns such a
 * function on.
 *
 * Calls the vault makes through its own execute are read as its own, and those it runs for a sub-vault through
 * MortiseSubVaults.exec as the sub-vault's; calls through the vault's Safe module or transaction path are not signed.
 * What a call schedules on the vault's hook or a Mortise timelock is read after everything that runs at once, each
 * schedule after the ones before it; a scheduled call is a root operation of its own, read again when the SDK sends
 * it. Calls that only take access away, or set a credit delegation to zero, read nothing; the chain is read only for
 * a grant, a new debt or a call adapter function turned on.
 */
export async function assertAaveV3Separation(client: PublicClient, vault: Address, c: RootCall, hook: Address = zeroAddress): Promise<void> {
  const ownTimelocks = timelocksOf(hook);
  const timelocks = timelocksOf(zeroAddress);
  let pool: Address | undefined;
  const poolOf = async () => (pool ??= await aaveV3Pool(client));
  const kept = new Map<string, Set<string>>();
  const keptOf = async (adapter: Address) => {
    const key = adapter.toLowerCase();
    if (!kept.has(key)) kept.set(key, await keptPoolFunctions(client, adapter, await poolOf()));
    return kept.get(key)!;
  };
  // Per vault, across runs: Aave adapter access and markets as the calls set them, the actors given the adapter in
  // this operation and whether one still had it after a run, what the chain holds (read only for a grant or a new
  // debt), and whether a debt was opened.
  type VaultState = {
    vault: Address;
    access: Map<string, boolean>;
    markets: Map<string, boolean>;
    granted: Set<string>;
    grantLive: boolean;
    chain?: Address[];
    chainMarkets?: { adapter: Address; market: Hex }[];
    opened: boolean;
  };
  // A call adapter function turned on before this operation that opens a debt or reaches the collateral on the pool,
  // still on as the runs read so far leave the markets.
  const assertNoKeptOn = async (st: VaultState, what: string) => {
    st.chainMarkets ??= await keptMarketsOn(client, st.vault, keptOf);
    for (const m of st.chainMarkets) {
      if (st.markets.get(`${m.adapter.toLowerCase()}:${m.market.toLowerCase()}`) ?? true) {
        throw new Error(`call adapter ${m.adapter} has a function turned on that opens a debt for the vault or reaches its collateral on the Aave adapter's pool, and ${SEPARATE}: ${what}; turn that function off first`);
      }
    }
  };
  const opensWithGrant = (v: Address) =>
    new Error(`the operation opens a debt on the Aave adapter's pool for vault ${v} and gives an actor the Aave adapter, and ${SEPARATE}: send one without the other`);
  const state = new Map<string, VaultState>();
  const queue: { vault: Address; calls: Call[]; depth: number }[] = [{ vault, calls: topCalls(c), depth: 0 }];
  while (queue.length) {
    const run = queue.shift()!;
    for (const g of callsByVault(run.vault, run.calls)) {
      const key = g.vault.toLowerCase();
      const st: VaultState = state.get(key) ?? { vault: g.vault, access: new Map(), markets: new Map(), granted: new Set(), grantLive: false, opened: false };
      state.set(key, st);
      const grants = new Set<string>();
      const enabled: { adapter: Address; market?: Hex }[] = [];
      const borrowing: Call[] = [];
      for (const x of g.calls) {
        if ((key === vault.toLowerCase() ? ownTimelocks : timelocks).has(x.to.toLowerCase())) {
          const later = readSchedule(x, run.depth);
          if (later) {
            queue.push({ vault: g.vault, calls: topCalls(later), depth: run.depth + 1 });
            continue;
          }
        }
        const s = sel(x.data);
        if (isAddressEqual(x.to, mortise.gate) && s === GATE.setAdapterAccess) {
          const a = argsOf<readonly [Address, Address, boolean]>(gateAbi, x.data!);
          if (!a) continue;
          if (isAddressEqual(a[1], mortise.aaveV3)) {
            st.access.set(a[0].toLowerCase(), a[2]);
            if (a[2]) grants.add(a[0].toLowerCase());
          } else if (a[2] && !MORTISE_CONTRACTS.has(a[1].toLowerCase())) enabled.push({ adapter: a[1] });
        } else if (isAddressEqual(x.to, mortise.gate) && s === GATE.setMarket) {
          const a = argsOf<readonly [Address, Hex, boolean]>(gateAbi, x.data!);
          if (!a) continue;
          st.markets.set(`${a[0].toLowerCase()}:${a[1].toLowerCase()}`, a[2]);
          if (a[2] && !MORTISE_CONTRACTS.has(a[0].toLowerCase())) enabled.push({ adapter: a[0], market: a[1] });
        } else if (BORROWING.has(s)) {
          // Setting a credit delegation to zero takes it away; nothing to read.
          if (s === AAVE.approveDelegation && (argsOf<readonly [Address, bigint]>(aaveAbi, x.data!)?.[1] ?? 0n) === 0n) continue;
          borrowing.push(x);
        }
      }

      // A call adapter function on the pool is judged by the markets as this run leaves them.
      for (const e of enabled) {
        const fns = await keptOf(e.adapter);
        if (fns.size === 0) continue;
        let on = false;
        for (const m of e.market ? [e.market.toLowerCase()] : fns) {
          if (!fns.has(m)) continue;
          const set = st.markets.get(`${e.adapter.toLowerCase()}:${m}`);
          if (set ?? (await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isMarket", args: [g.vault, e.adapter, m as Hex] }))) on = true;
        }
        if (on) throw new Error(`call adapter ${e.adapter} lists a function that opens a debt for the vault or reaches its collateral on the Aave adapter's pool, and ${SEPARATE}: that function is not turned on; use the Aave adapter to supply and withdraw`);
      }

      let opens = false;
      for (const x of borrowing) if (await opensAaveDebt(client, g.vault, await poolOf(), x)) opens = true;
      const openedBefore = st.opened;
      if (opens) st.opened = true;

      // Judged by the access as this run leaves it: a grant taken back in the same run gives nothing.
      const live = [...grants].filter((a) => st.access.get(a));
      for (const a of live) st.granted.add(a);
      if (live.length > 0) {
        if (opens || openedBefore) throw opensWithGrant(g.vault);
        await assertNoKeptOn(st, "the Aave adapter is not given to an actor");
        st.grantLive = true;
      }
      if (opens) {
        if ([...st.granted].some((a) => st.access.get(a))) throw opensWithGrant(g.vault);
        st.chain ??= await aaveV3Actors(client, g.vault);
        const actors = new Map(st.chain.map((a) => [a.toLowerCase(), true] as [string, boolean]));
        for (const [a, allowed] of st.access) actors.set(a, allowed);
        if ([...actors.values()].some(Boolean)) {
          throw new Error(`an actor of vault ${g.vault} may use the Aave adapter, and ${SEPARATE}: the vault does not borrow on the adapter's pool; take that access away first (aaveV3Exposure lists the calls)`);
        }
        // Call adapter functions turned on before, that open a debt or reach the collateral on the pool.
        await assertNoKeptOn(st, "the vault does not borrow on the adapter's pool");
      }
    }
  }
  // A vault that gave an actor the Aave adapter, for any time, is read for a debt or a credit delegation it holds.
  for (const st of state.values()) {
    if (!st.grantLive) continue;
    const [, debt] = await client.readContract({ address: await poolOf(), abi: aaveAbi, functionName: "getUserAccountData", args: [st.vault] });
    if (debt > 0n || (await hasOpenDelegation(client, st.vault, await poolOf()))) {
      throw new Error(`vault ${st.vault} has a debt or a credit delegation on the Aave adapter's pool, and ${SEPARATE}: the adapter is not given to an actor; repay and take the delegation back first, or keep Aave to the owner`);
    }
  }
}

/** The call adapter functions `vault` has turned on, from its MarketSet logs, that keptPoolFunctions lists. */
async function keptMarketsOn(client: PublicClient, vault: Address, keptOf: (adapter: Address) => Promise<Set<string>>) {
  const { logs, head } = await gateLogs(client, "MarketSet", { vault }, deployBlock);
  const seen = new Map<string, { adapter: Address; market: Hex }>();
  for (const l of logs) {
    if (!l.args.adapter || !l.args.market || !l.args.allowed || MORTISE_CONTRACTS.has(l.args.adapter.toLowerCase())) continue;
    seen.set(`${l.args.adapter.toLowerCase()}:${l.args.market.toLowerCase()}`, { adapter: getAddress(l.args.adapter), market: l.args.market });
  }
  const on: { adapter: Address; market: Hex }[] = [];
  for (const m of seen.values()) {
    if (!(await keptOf(m.adapter)).has(m.market.toLowerCase())) continue;
    if (await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isMarket", args: [vault, m.adapter, m.market], blockNumber: head })) on.push(m);
  }
  return on;
}

/** Whether a call opens a debt for `vault` on `pool`: a borrow or flash loan on its behalf, or credit delegation from it. */
async function opensAaveDebt(client: PublicClient, vault: Address, pool: Address, x: Call): Promise<boolean> {
  const s = sel(x.data);
  if (isAddressEqual(x.to, pool)) {
    if (s === AAVE.borrowL2) return true;
    if (s === AAVE.borrow) {
      const a = argsOf<readonly [Address, bigint, bigint, number, Address]>(aaveAbi, x.data!);
      return !!a && isAddressEqual(a[4], vault);
    }
    if (s === AAVE.flashLoan) {
      const a = argsOf<readonly [Address, readonly Address[], readonly bigint[], readonly bigint[], Address, Hex, number]>(aaveAbi, x.data!);
      return !!a && isAddressEqual(a[4], vault) && a[3].some((m) => m !== 0n);
    }
    return false;
  }
  return s === AAVE.approveDelegation && (await isPoolDebtToken(client, x.to, pool));
}

/** Whether `token` is a debt token of `pool`: credit delegation is set there, and the same function elsewhere is not Aave's. */
async function isPoolDebtToken(client: PublicClient, token: Address, pool: Address): Promise<boolean> {
  try {
    return isAddressEqual(await client.readContract({ address: token, abi: aaveAbi, functionName: "POOL" }), pool);
  } catch (e) {
    if (contractSaidNo(e)) return false;
    throw e;
  }
}

/**
 * The markets of a Mortise call adapter's functions that a vault does not turn on: those AAVE_POOL_KEPT lists on
 * `pool`, and credit delegation on one of its debt tokens. Mortise's own adapters and other contracts list none.
 */
async function keptPoolFunctions(client: PublicClient, adapter: Address, pool: Address): Promise<Set<string>> {
  const markets = new Set<string>();
  if (MORTISE_CONTRACTS.has(adapter.toLowerCase()) || !(await callAdapterVersion(client, adapter))) return markets;
  const info = await callAdapterInfo(client, adapter);
  for (const f of info.functions) {
    const s = f.selector.toLowerCase();
    if (isAddressEqual(f.target, pool) ? AAVE_POOL_KEPT.has(s) : s === AAVE.approveDelegation && (await isPoolDebtToken(client, f.target, pool))) {
      markets.add(f.market.toLowerCase());
    }
  }
  return markets;
}

const GRANT = { setAgent: sig("setAgent(address,uint64)") };
const RESERVED_TARGETS = new Set(CALL_ADAPTER_V2_RESERVED.map((a) => a.toLowerCase()));
const GATE_VIEW = "0x17a90943"; // GATE()
const TANKS_VIEW = "0x30a02777"; // TANKS()

/** Whether a failed eth_call carries the node's own sign of a revert; any other failure means the chain did not answer. */
function nodeReverted(err: unknown): boolean {
  for (let e: unknown = err, depth = 0; e && typeof e === "object" && depth < 20; depth++, e = (e as { cause?: unknown }).cause) {
    const x = e as { code?: unknown; details?: unknown; shortMessage?: unknown; message?: unknown };
    if (x.code === 3 || [x.details, x.shortMessage, x.message].some((m) => typeof m === "string" && /execution reverted/i.test(m))) return true;
  }
  return false;
}

/** The address a view with no arguments returns, or undefined when it reverts or returns anything else (as the V2 adapter reads it). */
async function readsAddress(client: PublicClient, target: Address, view: Hex): Promise<Address | undefined> {
  let data: Hex | undefined;
  try {
    data = (await client.call({ to: target, data: view })).data;
  } catch (e) {
    if (nodeReverted(e)) return undefined;
    throw e;
  }
  if (!data || data.length !== 66 || !/^0x0{24}/.test(data)) return undefined;
  return getAddress(`0x${data.slice(26)}`);
}

/**
 * The functions of a call adapter from the first factory (MortiseCallAdapterFactory) that call a Mortise contract:
 * one the V2 factory reserves, one that names the Mortise Gate as its GATE (an adapter, a lease, an agent), or a tank
 * of a reserved tank factory. Such a function runs as the vault against a contract that trusts the vault as its
 * caller, such as BellwetherGuard or MortisePauseGuard, so the V2 factory refuses to list it. Empty for a V2 adapter
 * or any other contract.
 */
export async function v1MortiseFunctions(client: PublicClient, adapter: Address): Promise<CallAdapterFunction[]> {
  if (MORTISE_CONTRACTS.has(adapter.toLowerCase()) || (await callAdapterVersion(client, adapter)) !== 1) return [];
  const info = await callAdapterInfo(client, adapter);
  const found: CallAdapterFunction[] = [];
  for (const f of info.functions) {
    if (RESERVED_TARGETS.has(f.target.toLowerCase())) {
      found.push(f);
      continue;
    }
    const gateOf = await readsAddress(client, f.target, GATE_VIEW);
    if (gateOf && isAddressEqual(gateOf, mortise.gate)) {
      found.push(f);
      continue;
    }
    const tanks = await readsAddress(client, f.target, TANKS_VIEW);
    if (tanks && RESERVED_TARGETS.has(tanks.toLowerCase())) found.push(f);
  }
  return found;
}

/** Whether `agent` is a quantum agent v1 (MortiseQuantumAgent), read from its code. */
async function isQuantumAgentV1(client: PublicClient, agent: Address): Promise<boolean> {
  const code = await client.getCode({ address: agent });
  return !!code && code !== "0x" && keccak256(code) === QUANTUM_AGENT_CODE_HASHES.v1;
}

const FACTORY_CREATE = sig("create((address,bytes4,uint8,uint256,uint32,(uint8,uint8,bytes32)[])[],address[],bytes32)");

/**
 * Keeps grants off a vault that the contracts still accept but Mortise does not sign:
 * - a call adapter from the first factory that lists a function calling a Mortise contract (v1MortiseFunctions):
 *   a root call is not signed when it gives an actor such an adapter or turns one of those functions on;
 * - an adapter with no code yet: access to it, or one of its functions, is given only in the operation that creates
 *   it through MortiseCallAdapterFactoryV2, whose list cannot call a Mortise contract;
 * - any call to the first call adapter factory: new adapters come from the V2 factory (createCallAdapter);
 * - a quantum agent v1, which acts on its HSS signature alone: a root call that names one as an agent is not signed.
 *   Name a co-signed agent (v1.1), or move an agent v1's place to one with moveAgentCalls. An address with no code yet
 *   cannot show what will be deployed there, so naming one is signed: make agents with createCosignedAgent, and use
 *   agentCalls with the agent's key and co-signer to prove such an address before naming it.
 * Calls that only take access away read nothing. Calls are read as assertAaveV3Separation reads them: the vault's own,
 * its sub-vaults', and what it schedules.
 */
export async function assertSafeGrants(client: PublicClient, vault: Address, c: RootCall, hook: Address = zeroAddress): Promise<void> {
  const ownTimelocks = timelocksOf(hook);
  const timelocks = timelocksOf(zeroAddress);
  // Every call of the operation, schedules included, read first: an adapter may be created after its grant in a batch.
  const all: Call[] = [];
  const queue: { vault: Address; calls: Call[]; depth: number }[] = [{ vault, calls: topCalls(c), depth: 0 }];
  while (queue.length) {
    const run = queue.shift()!;
    for (const g of callsByVault(run.vault, run.calls)) {
      for (const x of g.calls) {
        if ((isAddressEqual(g.vault, vault) ? ownTimelocks : timelocks).has(x.to.toLowerCase())) {
          const later = readSchedule(x, run.depth);
          if (later) {
            queue.push({ vault: g.vault, calls: topCalls(later), depth: run.depth + 1 });
            continue;
          }
        }
        all.push(x);
      }
    }
  }
  const made = new Set<string>();
  for (const x of all) {
    if (isAddressEqual(x.to, mortise.callAdapters)) {
      throw new Error("the operation calls the first call adapter factory; new call adapters come from MortiseCallAdapterFactoryV2 (createCallAdapter)");
    }
    if (isAddressEqual(x.to, mortise.callAdaptersV2) && sel(x.data) === FACTORY_CREATE) {
      const a = argsOf<readonly [readonly unknown[], readonly Address[], Hex]>(callAdapterFactoryV2Abi, x.data!);
      if (!a) continue;
      const adapter = await client.readContract({ address: mortise.callAdaptersV2, abi: callAdapterFactoryV2Abi, functionName: "predict", args: a as never });
      made.add(adapter.toLowerCase());
    }
  }
  const read = new Map<string, Promise<CallAdapterFunction[]>>();
  const unsafeOf = (adapter: Address) => {
    const key = adapter.toLowerCase();
    if (!read.has(key)) read.set(key, v1MortiseFunctions(client, adapter));
    return read.get(key)!;
  };
  const refuse = (adapter: Address, f: CallAdapterFunction) =>
    new Error(`call adapter ${adapter} comes from the first factory and its function ${f.index} calls Mortise contract ${f.target}, which trusts the vault as its caller; a V2 adapter cannot list it, and the vault does not give it to an actor`);
  const assertCode = async (adapter: Address) => {
    if (made.has(adapter.toLowerCase())) return;
    const code = await client.getCode({ address: adapter });
    if (!code || code === "0x") {
      throw new Error(`${adapter} has no code yet; give access to a new call adapter only in the operation that creates it through MortiseCallAdapterFactoryV2 (createCallAdapter)`);
    }
  };
  for (const x of all) {
    if (!isAddressEqual(x.to, mortise.gate)) continue;
    const s = sel(x.data);
    if (s === GRANT.setAgent) {
      const a = argsOf<readonly [Address, bigint]>(gateAbi, x.data!);
      if (a && a[1] !== 0n && (await isQuantumAgentV1(client, a[0]))) {
        throw new Error(`${a[0]} is a quantum agent v1, which acts on its HSS signature alone; name a co-signed agent (v1.1) instead, or move its place to one with moveAgentCalls`);
      }
    } else if (s === GATE.setAdapterAccess) {
      const a = argsOf<readonly [Address, Address, boolean]>(gateAbi, x.data!);
      if (!a || !a[2]) continue;
      await assertCode(a[1]);
      const [first] = await unsafeOf(a[1]);
      if (first) throw refuse(a[1], first);
    } else if (s === GATE.setMarket) {
      const a = argsOf<readonly [Address, Hex, boolean]>(gateAbi, x.data!);
      if (!a || !a[2]) continue;
      await assertCode(a[0]);
      const hit = (await unsafeOf(a[0])).find((f) => f.market.toLowerCase() === a[1].toLowerCase());
      if (hit) throw refuse(a[0], hit);
    }
  }
}
