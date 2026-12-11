import {
  encodeAbiParameters,
  encodeFunctionData,
  getAddress,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseAbiItem,
  toFunctionSelector,
  toHex,
  zeroAddress,
  type AbiFunction,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { callAdapterAbi, callAdapterFactoryAbi, callAdapterFactoryV2Abi, gateAbi } from "./abis.ts";
import { callAdaptersDeployBlock, mortise } from "./addresses.ts";
import type { Call } from "./userop.ts";

/**
 * MortiseCallAdapterV2 lets an agent call a fixed list of functions on other contracts, such as the keeper function of
 * a protocol whose admin rights the vault holds. The list never changes after the factory creates the adapter; the
 * vault turns each function on with the Gate's setMarket. New adapters come from MortiseCallAdapterFactoryV2; adapters
 * the first factory made keep working and are read the same way.
 */

/** The adapter's Check enum, in its order. Two rules on one word make a range; a lower bound needs an upper one. */
export const CALL_CHECK = { Equal: 0, AtMost: 1, AtLeast: 2, SignedAtMost: 3, SignedAtLeast: 4, Vault: 5 } as const;
export type CallCheck = keyof typeof CALL_CHECK;
const CHECK_NAME = Object.fromEntries(Object.entries(CALL_CHECK).map(([k, v]) => [v, k])) as Record<number, CallCheck>;

/** A limit on argument word `index` (0 is the first word after the selector); `value` is the 32-byte word. */
export interface CallArgRule {
  index: number;
  check: CallCheck;
  value: Hex;
}

/** One function an agent may call through the adapter, as the factory takes it. */
export interface CallSpec {
  target: Address;
  /** The function's selector; 0x00000000 is a plain ETH send with empty call data. */
  selector: Hex;
  /** Number of 32-byte argument words; the call data must be exactly 4 + 32 * words bytes. */
  words: number;
  /** The most ETH one call may carry, in wei; 0 means none. */
  maxValue: bigint;
  /** Seconds between two calls of this function by one vault; 0 means none. */
  minInterval: number;
  /** In increasing word order. */
  args: CallArgRule[];
}

/** One call in an action: the listed function's index, the ETH it carries and its argument words. */
export interface CallStep {
  spec: number;
  value?: bigint;
  /** The argument words, without the selector: exactly 32 * words bytes. */
  args: Hex;
}

export const CALL_ADAPTER_MAX_SPECS = 64;
export const CALL_ADAPTER_MAX_WORDS = 32;
export const CALL_ADAPTER_MAX_WATCHED = 16;

/** The salt the Mortise app creates keeper adapters with, so the same list gives the same address from the SDK. */
export const KEEPER_SALT: Hex = keccak256(toHex("mortise.keeper.v1"));

/**
 * Every selector the V2 adapter refuses at creation, with its function: these calls stay on the vault's root path.
 * The first adapter refused the first 55 of them.
 */
export const CALL_ADAPTER_REFUSED: Readonly<Record<Hex, string>> = {
  "0x095ea7b3": "approve(address,uint256)",
  "0x39509351": "increaseAllowance(address,uint256)",
  "0xd505accf": "permit(address,address,uint256,uint256,uint8,bytes32,bytes32)",
  "0x8fcbaf0c": "permit(address,address,uint256,uint256,bool,uint8,bytes32,bytes32)",
  "0x87517c45": "approve(address,address,uint160,uint48)",
  "0xa22cb465": "setApprovalForAll(address,bool)",
  "0xa9059cbb": "transfer(address,uint256)",
  "0x23b872dd": "transferFrom(address,address,uint256)",
  "0x4000aea0": "transferAndCall(address,uint256,bytes)",
  "0x42842e0e": "safeTransferFrom(address,address,uint256)",
  "0xb88d4fde": "safeTransferFrom(address,address,uint256,bytes)",
  "0xf242432a": "safeTransferFrom(address,address,uint256,uint256,bytes)",
  "0x2eb2c2d6": "safeBatchTransferFrom(address,address,uint256[],uint256[],bytes)",
  "0x9bd9bbc6": "send(address,uint256,bytes)",
  "0x959b8c3f": "authorizeOperator(address)",
  "0x5c19a95c": "delegate(address)",
  "0xc3cda520": "delegateBySig(address,uint256,uint256,uint8,bytes32,bytes32)",
  "0xf2fde38b": "transferOwnership(address)",
  "0x715018a6": "renounceOwnership()",
  "0x13af4035": "setOwner(address)",
  "0xa6f9dae1": "changeOwner(address)",
  "0xc42069ec": "setPendingOwner(address)",
  "0x2f2ff15d": "grantRole(bytes32,address)",
  "0xd547741f": "revokeRole(bytes32,address)",
  "0x36568abe": "renounceRole(bytes32,address)",
  "0x634e93da": "beginDefaultAdminTransfer(address)",
  "0x704b6c02": "setAdmin(address)",
  "0xb71d1a0c": "_setPendingAdmin(address)",
  "0x3659cfe6": "upgradeTo(address)",
  "0x4f1ef286": "upgradeToAndCall(address,bytes)",
  "0x8f283970": "changeAdmin(address)",
  "0x99a88ec4": "upgrade(address,address)",
  "0x9623609d": "upgradeAndCall(address,address,bytes)",
  "0x7eff275e": "changeProxyAdmin(address,address)",
  "0x0d582f13": "addOwnerWithThreshold(address,uint256)",
  "0xe318b52b": "swapOwner(address,address,address)",
  "0x610b5925": "enableModule(address)",
  "0xe19a9dd9": "setGuard(address)",
  "0xf08a0323": "setFallbackHandler(address)",
  "0x6a761202": "execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)",
  "0x468721a7": "execTransactionFromModule(address,uint256,bytes,uint8)",
  "0x5229073f": "execTransactionFromModuleReturnData(address,uint256,bytes,uint8)",
  "0xd4d9bdcd": "approveHash(bytes32)",
  "0xac9650d8": "multicall(bytes[])",
  "0x5ae401dc": "multicall(uint256,bytes[])",
  "0x1f0464d1": "multicall(bytes32,bytes[])",
  "0xb61d27f6": "execute(address,uint256,bytes)",
  "0x47e1da2a": "executeBatch(address[],uint256[],bytes[])",
  "0x252dba42": "aggregate((address,bytes)[])",
  "0x82ad56cb": "aggregate3((address,bool,bytes)[])",
  "0xbce38bd7": "tryAggregate(bool,(address,bytes)[])",
  "0x01d5062a": "schedule(address,uint256,bytes,bytes32,bytes32,uint256)",
  "0x8f2a0bb0": "scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)",
  "0xda5ae288": "setVaultTokens(address[])",
  "0x6f8757a8": "markCalled(uint256)",
  "0xd73dd623": "increaseApproval(address,uint256)",
  "0xcae9ca51": "approveAndCall(address,uint256,bytes)",
  "0x36c78516": "transferFrom(address,address,uint160,address)",
  "0x2b67b570": "permit(address,((address,uint160,uint48,uint48),address,uint256),bytes)",
  "0x2a2d80d1": "permit(address,((address,uint160,uint48,uint48)[],address,uint256),bytes)",
  "0xe3ee160e": "transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)",
  "0xcf092995": "transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,bytes)",
  "0xef55bec6": "receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)",
  "0x88b7ab63": "receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,bytes)",
  "0x558a7297": "setOperator(address,bool)",
  "0x426a8493": "approve(address,uint256,uint256)",
  "0x095bcdb6": "transfer(address,uint256,uint256)",
  "0xfe99049a": "transferFrom(address,address,uint256,uint256)",
  "0xeecea000": "setAuthorization(address,bool)",
  "0x8069218f": "setAuthorizationWithSig((address,address,bool,uint256,uint256),(uint8,bytes32,bytes32))",
  "0xc04a8a10": "approveDelegation(address,uint256)",
  "0x0b52d558": "delegationWithSig(address,address,uint256,uint256,uint8,bytes32,bytes32)",
  "0x110496e5": "allow(address,bool)",
  "0xbb24d994": "allowBySig(address,address,bool,uint256,uint256,uint8,bytes32,bytes32)",
  "0xf04e283e": "completeOwnershipHandover(address)",
  "0x1c10893f": "grantRoles(address,uint256)",
  "0x4a4ee7b1": "revokeRoles(address,uint256)",
  "0x183a4f6e": "renounceRoles(uint256)",
  "0xd2423b51": "batch(bytes[],bool)",
  "0xdd46508f": "modifyLiquidities(bytes,uint256)",
  "0xf8dc5dd9": "removeOwner(address,address,uint256)",
  "0x694e80c3": "changeThreshold(uint256)",
  "0xe009cfde": "disableModule(address,address)",
  "0xe068df37": "setModuleGuard(address)",
  "0x9517e29f": "installModule(uint256,address,bytes)",
  "0xa71763a8": "uninstallModule(uint256,address,bytes)",
  "0xe9ae5c53": "execute(bytes32,bytes)",
  "0xd691c964": "executeFromExecutor(bytes32,bytes)",
  "0x34fcd5be": "executeBatch((address,uint256,bytes)[])",
  "0x8d80ff0a": "multiSend(bytes)",
  "0x3593564c": "execute(bytes,bytes[],uint256)",
  "0x24856bc3": "execute(bytes,bytes[])",
  "0x1f931c1c": "diamondCut((address,uint8,bytes4[])[],address,bytes)",
  "0x4dd18bf5": "setPendingAdmin(address)",
  "0x7a9e5e4b": "setAuthority(address)",
  "0x79cc6790": "burnFrom(address,uint256)",
};

const stepsType = [
  {
    type: "tuple[]",
    components: [
      { name: "spec", type: "uint256" },
      { name: "value", type: "uint256" },
      { name: "args", type: "bytes" },
    ],
  },
] as const;

/** The adapter's action data: abi.encode(Step[]), the calls run in order as one batch. */
export function encodeCallSteps(steps: CallStep[]): Hex {
  if (steps.length === 0) throw new Error("give at least one call step");
  steps.forEach((s, i) => {
    if (!/^0x([0-9a-fA-F]{2})*$/.test(s.args)) throw new Error(`call step ${i}: args must be whole bytes of 0x hex`);
  });
  return encodeAbiParameters(stepsType, [steps.map((s) => ({ spec: BigInt(s.spec), value: s.value ?? 0n, args: s.args }))]);
}

/** The market the vault lists with gate.setMarket to turn on function `index` of an adapter. */
export function callMarket(index: number, target: Address, selector: Hex): Hex {
  return keccak256(encodeAbiParameters([{ type: "uint256" }, { type: "address" }, { type: "bytes4" }], [BigInt(index), target, selector]));
}

/** A function from its signature, such as "report(uint256)" or "function report(uint256 value)". */
export function callFunction(signature: string): AbiFunction {
  const text = signature.trim().startsWith("function ") ? signature.trim() : `function ${signature.trim()}`;
  let item;
  try {
    item = parseAbiItem(text);
  } catch {
    throw new Error(`"${signature}" is not a function signature such as report(uint256)`);
  }
  if (item.type !== "function") throw new Error(`"${signature}" is not a function`);
  return item;
}

/** The argument words of a call to `signature` with `values`, without the selector, as a CallStep takes them. */
export function callArgs(signature: string, values: readonly unknown[]): Hex {
  const fn = callFunction(signature);
  if (values.length !== fn.inputs.length) throw new Error(`${fn.name} takes ${fn.inputs.length} arguments, ${values.length} given`);
  return fn.inputs.length === 0 ? "0x" : encodeAbiParameters(fn.inputs, values as unknown[]);
}

/**
 * The 32-byte word of a rule's value: a number, an address or a 32-byte hex value. 40 hex digits read as an address
 * (left-padded); give any other short value, such as a bytes20, as its full 32-byte word.
 */
export function callWord(v: bigint | number | Address | Hex | boolean): Hex {
  if (typeof v === "boolean") return encodeAbiParameters([{ type: "bool" }], [v]);
  if (typeof v === "number" && !Number.isSafeInteger(v)) throw new Error(`${v} is not an exact integer; give it as a bigint`);
  if (typeof v === "bigint" || typeof v === "number") return encodeAbiParameters([{ type: BigInt(v) < 0n ? "int256" : "uint256" }], [BigInt(v)]);
  if (/^0x[0-9a-fA-F]{40}$/.test(v)) return encodeAbiParameters([{ type: "address" }], [v as Address]);
  if (/^0x[0-9a-fA-F]{64}$/.test(v)) return v.toLowerCase() as Hex;
  throw new Error(`${v} is not a number, an address or a 32-byte value`);
}

type RuleValue = bigint | number | Address | Hex | boolean;

const isDynamicType = (t: string) => t === "bytes" || t === "string" || t.endsWith("[]");
const isElementary = (t: string) => /^(address|bool|u?int\d*|bytes([1-9]|[12]\d|3[0-2]))$/.test(t);

/**
 * A spec for `signature` on `target`: the selector and the number of words come from the signature, and `rules` name
 * arguments by position (`arg`). A function with a dynamic argument (bytes, string, or an array of fixed-size values)
 * needs `shape`, sample values with the lengths every call will use: the spec then fixes the call's length and pins
 * each dynamic argument's offset and length word with Equal, so a rule on its content binds. Rule that content by
 * its word (`word`, 0 being the first word after the selector); every later call must keep the same lengths.
 */
export function callSpec(o: {
  target: Address;
  signature: string;
  maxValue?: bigint;
  minInterval?: number;
  shape?: readonly unknown[];
  rules?: ({ check: CallCheck; value?: RuleValue } & ({ arg: number; word?: undefined } | { word: number; arg?: undefined }))[];
}): CallSpec {
  const fn = callFunction(o.signature);
  const odd = fn.inputs.find((p) => !isElementary(p.type) && !(isDynamicType(p.type) && (p.type === "bytes" || p.type === "string" || isElementary(p.type.slice(0, -2)))));
  if (odd) throw new Error(`${fn.name} takes ${odd.type}; list it with raw words and pin every offset and length word with Equal`);
  const dynamic = fn.inputs.map((p, i) => (isDynamicType(p.type) ? i : -1)).filter((i) => i >= 0);
  const pins: CallArgRule[] = [];
  let words = fn.inputs.length;
  if (dynamic.length) {
    if (!o.shape) throw new Error(`${fn.name} takes ${fn.inputs[dynamic[0]!]!.type}: give shape, sample values with the lengths every call will use`);
    const encoded = callArgs(o.signature, o.shape);
    words = (encoded.length - 2) / 64;
    const word = (i: number) => `0x${encoded.slice(2 + i * 64, 2 + (i + 1) * 64)}` as Hex;
    for (const i of dynamic) {
      const offset = word(i);
      pins.push({ index: i, check: "Equal", value: offset });
      const at = Number(BigInt(offset) / 32n);
      pins.push({ index: at, check: "Equal", value: word(at) });
    }
  } else if (o.shape) throw new Error(`${fn.name} has no dynamic argument; leave shape out`);
  const pinned = new Set(pins.map((r) => r.index));
  const user = (o.rules ?? []).map((r) => {
    const index = r.word ?? r.arg!;
    const what = r.word !== undefined ? `word ${r.word}` : `argument ${r.arg}`;
    if (r.arg !== undefined && dynamic.includes(r.arg)) throw new Error(`argument ${r.arg} is ${fn.inputs[r.arg]!.type}; rule its content by word`);
    if (r.arg !== undefined && (r.arg < 0 || r.arg >= fn.inputs.length)) throw new Error(`${fn.name} has no argument ${r.arg}`);
    if (pinned.has(index)) throw new Error(`${what} is an offset or length word; the spec pins it already`);
    return { index, check: r.check, value: r.check === "Vault" ? (`0x${"0".repeat(64)}` as Hex) : callWord(must(r.value, `the ${r.check} rule on ${what}`)) };
  });
  const args = [...pins, ...user].sort((a, b) => a.index - b.index);
  if (words > CALL_ADAPTER_MAX_WORDS) throw new Error(`${fn.name} with this shape takes ${words} words; an adapter takes at most ${CALL_ADAPTER_MAX_WORDS}`);
  return { target: getAddress(o.target), selector: toFunctionSelector(fn), words, maxValue: o.maxValue ?? 0n, minInterval: o.minInterval ?? 0, args };
}

function must<T>(v: T | undefined, what: string): T {
  if (v === undefined) throw new Error(`${what} needs a value`);
  return v;
}

/**
 * The Mortise contracts no adapter may list, as the V2 factory holds them (its reservedTargets, in that order): every
 * contract deployed before it but the buyback burner and the fee splitter, whose keeper calls a vault that owns them
 * may run. The list is fixed in the factory, so contracts deployed later are not on it.
 */
export const CALL_ADAPTER_V2_RESERVED: readonly Address[] = (
  [
    "rootValidator", "gate", "setup", "factory", "subVaults", "signer", "timelock", "router", "uniswapV3",
    "uniswapV3Liquidity", "uniswapV4", "uniswapV4Liquidity", "ponsTrader", "pons", "flap", "morphoBlue", "erc4626",
    "transfer", "weth", "across", "familyTransfer", "dca", "automation", "rebalance", "uniswapV2", "pancakeV3",
    "pancakeInfinity", "aeroSlipstream", "oneInch", "sushi", "listaLending", "aaveV3", "priors", "beefy", "pendle",
    "aeroLiquidity", "lighter", "layerZeroOft", "ccip", "morphoBorrow", "erc8004", "x402Escrow", "x402", "pauseGuard",
    "compound", "quantumLock", "quantumSetup", "quantumFactory", "quantumSigner", "quantumTimelock", "quantumCheck",
    "quantumAgents", "gasTanks", "agentLeases", "exitTanks", "cosignedAgents", "restoreCounter", "slhDsa128s",
    "lockV2", "lockV2Setup", "lockV2Factory", "lockV2Signer", "lockV2Timelock", "lockV2Check", "gasTanksV2",
    "exitTanksV2", "bellwetherLadder", "creatorFeeSplitter", "bellwetherGuard", "x402Payer", "callAdapters",
    "oneInchV2", "agentLeasesV2",
  ] as const satisfies readonly (keyof typeof mortise)[]
).map((name) => mortise[name]);
const RESERVED = new Set(CALL_ADAPTER_V2_RESERVED.map((a) => a.toLowerCase()));

/**
 * Checks a list the way the V2 adapter's constructor does, without the chain: the count, the watched tokens, each
 * target against the Mortise contracts, each selector against the refused list, word counts and rule order and
 * pairing. The constructor also needs code at each target and each watched token, and refuses a target that names
 * the vault's Gate as its GATE (an adapter, a lease, an agent) or a tank of a Mortise tank factory, which only the
 * chain can say. Raw words cannot show a dynamic argument: for one, pin its offset and length words with Equal, as
 * callSpec does with a shape. Throws with the first problem.
 */
export function checkCallSpecs(specs: CallSpec[], watched: Address[] = []): void {
  if (specs.length === 0) throw new Error("list at least one function");
  if (specs.length > CALL_ADAPTER_MAX_SPECS) throw new Error(`an adapter lists at most ${CALL_ADAPTER_MAX_SPECS} functions`);
  if (watched.length > CALL_ADAPTER_MAX_WATCHED) throw new Error(`an adapter watches at most ${CALL_ADAPTER_MAX_WATCHED} tokens`);
  watched.forEach((t, i) => {
    if (isAddressEqual(t, zeroAddress)) throw new Error("a watched token cannot be address zero");
    if (watched.slice(0, i).some((u) => isAddressEqual(u, t))) throw new Error(`${t} is watched twice`);
  });
  specs.forEach((s, i) => {
    const at = `function ${i}`;
    if (BigInt(s.target) <= 1n) throw new Error(`${at}: addresses 0 and 1 are reserved by the Gate`);
    if (RESERVED.has(s.target.toLowerCase())) throw new Error(`${at}: ${s.target} is a Mortise contract; it stays on the root path`);
    const sel = s.selector.toLowerCase() as Hex;
    if (!/^0x[0-9a-f]{8}$/.test(sel)) throw new Error(`${at}: the selector must be 4 bytes`);
    const refused = CALL_ADAPTER_REFUSED[sel];
    if (refused) throw new Error(`${at}: ${refused} is refused by every call adapter; it stays on the root path`);
    if (!Number.isInteger(s.words) || s.words < 0 || s.words > CALL_ADAPTER_MAX_WORDS) throw new Error(`${at}: 0 to ${CALL_ADAPTER_MAX_WORDS} argument words`);
    if (sel === "0x00000000" && s.words !== 0) throw new Error(`${at}: a plain ETH send takes no arguments`);
    if (s.maxValue < 0n) throw new Error(`${at}: maxValue cannot be negative`);
    if (!Number.isInteger(s.minInterval) || s.minInterval < 0 || s.minInterval > 0xffffffff) throw new Error(`${at}: minInterval must fit 32 bits`);
    s.args.forEach((r, j) => {
      if (!Object.hasOwn(CALL_CHECK, r.check)) throw new Error(`${at}, rule ${j}: unknown check ${String(r.check)}`);
      if (!/^0x[0-9a-fA-F]{64}$/.test(r.value)) throw new Error(`${at}, rule ${j}: the value must be a 32-byte word`);
      if (!Number.isInteger(r.index) || r.index < 0 || r.index >= s.words) throw new Error(`${at}, rule ${j}: argument ${r.index} is past the function's ${s.words} words`);
      if (j > 0 && r.index < s.args[j - 1]!.index) throw new Error(`${at}, rule ${j}: rules must be in increasing argument order`);
      if (r.check === "Vault" && BigInt(r.value) !== 0n) throw new Error(`${at}, rule ${j}: a Vault rule takes value zero`);
      const pair = r.check === "AtLeast" ? "AtMost" : r.check === "SignedAtLeast" ? "SignedAtMost" : r.check === "SignedAtMost" ? "SignedAtLeast" : undefined;
      if (pair && !s.args.some((x) => x.index === r.index && x.check === pair)) throw new Error(`${at}, rule ${j}: ${r.check} needs ${pair} on the same argument`);
    });
  });
}

const specArgs = (specs: CallSpec[]) =>
  specs.map((s) => ({ target: s.target, selector: s.selector, words: s.words, maxValue: s.maxValue, minInterval: s.minInterval, args: s.args.map((r) => ({ index: r.index, check: CALL_CHECK[r.check], value: r.value })) }));

/** The adapter's address for this list, watched tokens and salt, from MortiseCallAdapterFactoryV2. */
export function predictCallAdapter(client: PublicClient, specs: CallSpec[], watched: Address[] = [], salt: Hex = KEEPER_SALT): Promise<Address> {
  checkCallSpecs(specs, watched);
  return client.readContract({ address: mortise.callAdaptersV2, abi: callAdapterFactoryV2Abi, functionName: "predict", args: [specArgs(specs), watched, salt] });
}

/**
 * The call that creates the adapter through MortiseCallAdapterFactoryV2 (anyone may send it; it returns the existing
 * one when it is already there).
 */
export function createCallAdapter(specs: CallSpec[], watched: Address[] = [], salt: Hex = KEEPER_SALT): Call {
  checkCallSpecs(specs, watched);
  return { to: mortise.callAdaptersV2, value: 0n, data: encodeFunctionData({ abi: callAdapterFactoryV2Abi, functionName: "create", args: [specArgs(specs), watched, salt] }) };
}

/**
 * Which Mortise factory made `adapter`: 2 for MortiseCallAdapterFactoryV2, 1 for the first factory, undefined for any
 * other contract. A first-factory adapter keeps working; its creation checks refused fewer functions and targets.
 */
export async function callAdapterVersion(client: PublicClient, adapter: Address): Promise<1 | 2 | undefined> {
  const [v2, v1] = await Promise.all([
    client.readContract({ address: mortise.callAdaptersV2, abi: callAdapterFactoryV2Abi, functionName: "isAdapter", args: [adapter] }),
    client.readContract({ address: mortise.callAdapters, abi: callAdapterFactoryAbi, functionName: "isAdapter", args: [adapter] }),
  ]);
  return v2 ? 2 : v1 ? 1 : undefined;
}

/**
 * The vault's Gate calls that let `actor` (an agent or a lease) use the adapter for the functions in `enable`, inside
 * the caps given. A function the vault never turns on cannot run, even with open markets. An outflow of a watched
 * token, or ETH a call carries, counts against the actor's cap for it.
 */
export function callAdapterSetup(o: { actor: Address; adapter: Address; specs: CallSpec[]; enable: number[]; caps?: { token: Address; limit: bigint; period: bigint }[] }): Call[] {
  const gateCall = (data: Hex): Call => ({ to: mortise.gate, value: 0n, data });
  const calls: Call[] = [gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [o.actor, o.adapter, true] }))];
  for (const i of new Set(o.enable)) {
    const s = o.specs[i];
    if (!s) throw new Error(`there is no function ${i} in the list`);
    calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setMarket", args: [o.adapter, callMarket(i, s.target, s.selector), true] })));
  }
  for (const c of o.caps ?? []) calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setCap", args: [o.actor, c.token, c.limit, c.period] })));
  return calls;
}

/** The vault's own call that sets the tokens measured around its actions on top of the adapter's watched list. */
export function callAdapterVaultTokens(adapter: Address, tokens: Address[]): Call {
  return { to: adapter, value: 0n, data: encodeFunctionData({ abi: callAdapterAbi, functionName: "setVaultTokens", args: [tokens] }) };
}

export interface CallAdapterFunction extends CallSpec {
  index: number;
  market: Hex;
  /** With a vault: whether the vault turned the function on. */
  enabled?: boolean;
  /** With a vault: when it last ran the function through this adapter (0 if never), and when it may next. */
  lastCall?: bigint;
  readyAt?: bigint;
}

/** What an adapter allows, read from the chain; with `vault`, also what that vault turned on and when each may run. */
export async function callAdapterInfo(client: PublicClient, adapter: Address, vault?: Address) {
  const a = { address: adapter, abi: callAdapterAbi } as const;
  // Checked first: any other contract fails the reads below with an error that names neither it nor the cause.
  const version = await callAdapterVersion(client, adapter);
  if (!version) throw new Error(`${adapter} was not created by a Mortise call adapter factory`);
  const [gate, count, watched, vaultTokens] = await Promise.all([
    client.readContract({ ...a, functionName: "GATE" }),
    client.readContract({ ...a, functionName: "specCount" }),
    client.readContract({ ...a, functionName: "watchedTokens" }),
    vault ? client.readContract({ ...a, functionName: "vaultTokens", args: [vault] }) : Promise.resolve(undefined),
  ]);
  const functions: CallAdapterFunction[] = await Promise.all(
    Array.from({ length: Number(count) }, async (_, index) => {
      const [s, market] = await Promise.all([client.readContract({ ...a, functionName: "spec", args: [BigInt(index)] }), client.readContract({ ...a, functionName: "marketOf", args: [BigInt(index)] })]);
      const spec: CallAdapterFunction = {
        index,
        target: s.target,
        selector: s.selector,
        words: s.words,
        maxValue: s.maxValue,
        minInterval: s.minInterval,
        args: s.args.map((r) => ({ index: r.index, check: CHECK_NAME[r.check]!, value: r.value })),
        market,
      };
      if (!vault) return spec;
      const [enabled, lastCall] = await Promise.all([
        client.readContract({ address: gate, abi: gateAbi, functionName: "isMarket", args: [vault, adapter, market] }),
        client.readContract({ ...a, functionName: "lastCall", args: [vault, BigInt(index)] }),
      ]);
      return { ...spec, enabled, lastCall, readyAt: lastCall === 0n ? 0n : lastCall + BigInt(s.minInterval) };
    }),
  );
  return { adapter, version, gate, watched, vaultTokens, functions };
}

/** What callAdaptersOf has read of one vault and actor's access, kept between calls so each call reads only new blocks. */
export interface CallAdapterScan {
  scannedTo: bigint;
  adapters: Map<string, Address>;
}

/**
 * The call adapters `actor` may use in `vault` now: every adapter the vault ever gave it access to, kept when the Gate
 * still allows it and a Mortise factory made it. Pass the same `scan` object (for the same vault and actor) to later calls
 * to read only the blocks after the last call.
 */
export async function callAdaptersOf(client: PublicClient, vault: Address, actor: Address, o: { fromBlock?: bigint; scan?: CallAdapterScan } = {}): Promise<Address[]> {
  const event = gateAbi.find((x) => x.type === "event" && x.name === "AdapterAccessSet")!;
  const head = await client.getBlockNumber({ cacheTime: 0 });
  const seen = new Map(o.scan?.adapters ?? []);
  const first = o.fromBlock ?? callAdaptersDeployBlock;
  // A later call reads the last 1000 blocks again, in case a node answered behind the head the first time.
  const from = o.scan ? o.scan.scannedTo + 1n - 1000n : first;
  let step = 500_000n;
  for (let start = from < first ? first : from; start <= head; ) {
    const end = start + step - 1n > head ? head : start + step - 1n;
    try {
      for (const log of await client.getLogs({ address: mortise.gate, event, args: { vault, actor }, fromBlock: start, toBlock: end })) {
        if (log.args.adapter) seen.set(log.args.adapter.toLowerCase(), getAddress(log.args.adapter));
      }
      start = end + 1n;
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
    }
  }
  // Kept only once the whole range was read.
  if (o.scan) {
    o.scan.adapters = seen;
    o.scan.scannedTo = head;
  }
  const out: Address[] = [];
  for (const adapter of seen.values()) {
    const [can, made] = await Promise.all([client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, actor, adapter] }), callAdapterVersion(client, adapter)]);
    if (can && made) out.push(adapter);
  }
  return out;
}

/**
 * A call step for listed function `index`, checked against the adapter's own list: the signature must be the listed
 * function's (the adapter puts its own selector in front of the words, so a wrong signature would send the words to
 * another function), and the words must fill exactly the listed count.
 */
export function callStepFor(fn: Pick<CallAdapterFunction, "index" | "selector" | "words">, call: { signature: string; values: readonly unknown[]; value?: bigint } | { args: Hex; value?: bigint }): CallStep {
  let args: Hex;
  if ("signature" in call) {
    const sel = toFunctionSelector(callFunction(call.signature));
    if (sel !== fn.selector.toLowerCase()) throw new Error(`function ${fn.index} is ${fn.selector}, not ${call.signature} (${sel})`);
    args = callArgs(call.signature, call.values);
  } else {
    if (!/^0x([0-9a-fA-F]{2})*$/.test(call.args)) throw new Error(`function ${fn.index}: args must be whole bytes of 0x hex`);
    args = call.args;
  }
  if ((args.length - 2) / 2 !== fn.words * 32) throw new Error(`function ${fn.index} takes ${fn.words} words (${fn.words * 32} bytes); ${(args.length - 2) / 2} given`);
  return { spec: fn.index, value: call.value ?? 0n, args };
}

/** The Ownable and Ownable2Step functions a handover uses. */
export const ownableAbi = parseAbi([
  "function owner() view returns (address)",
  "function pendingOwner() view returns (address)",
  "function transferOwnership(address newOwner)",
  "function acceptOwnership()",
]);

// EIP-1967 storage slots of a proxy's admin and beacon: whoever holds them replaces its code.
const SLOT_ADMIN = "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103";
const SLOT_BEACON = "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50";

/**
 * Handing a contract's ownership to a vault. propose is sent by the current owner (a wallet transaction, or a call of
 * its Safe); accept is the vault's own call, in a root operation, for contracts with a two-step handover. With a
 * one-step transferOwnership, propose alone finishes it, so check the vault can act as owner first.
 */
export const takeover = {
  propose: (contract: Address, vault: Address): Call => ({ to: contract, value: 0n, data: encodeFunctionData({ abi: ownableAbi, functionName: "transferOwnership", args: [vault] }) }),
  accept: (contract: Address): Call => ({ to: contract, value: 0n, data: encodeFunctionData({ abi: ownableAbi, functionName: "acceptOwnership" }) }),
};

/** A read that reverts (the contract has no such function) reads as undefined; any other failure is thrown. */
async function maybe<T>(p: Promise<T>): Promise<T | undefined> {
  try {
    return await p;
  } catch (err) {
    // By name: the caller's client may come from another copy of viem, so instanceof cannot be relied on. viem also
    // names an internal RPC error (-32603) a revert, so a revert counts only with the node's own sign of one.
    let reverted = false;
    let byNode = false;
    for (let e: unknown = err, depth = 0; e && typeof e === "object" && depth < 20; depth++, e = (e as { cause?: unknown }).cause) {
      const x = e as { name?: unknown; code?: unknown; details?: unknown; shortMessage?: unknown; message?: unknown };
      if (x.name === "ContractFunctionZeroDataError") return undefined;
      if (x.name === "ContractFunctionRevertedError") reverted = true;
      if (x.code === 3 || [x.details, x.shortMessage, x.message].some((m) => typeof m === "string" && /execution reverted/i.test(m))) byNode = true;
    }
    if (reverted && byNode) return undefined;
    throw err;
  }
}

const slotAddress = (word: Hex | undefined): Address | undefined => (word && BigInt(word) !== 0n ? getAddress(`0x${word.slice(-40)}`) : undefined);

/**
 * Who controls each contract, read at one block: its owner and pending owner, and for a proxy the EIP-1967 admin or
 * beacon and that holder's owner. `held` is true when the vault is the owner and, for a proxy, also holds its admin or
 * beacon (directly or as the owner of the ProxyAdmin or beacon), and no other address is its pending owner. A contract
 * whose owner() reverts reads as not held. Only Ownable control and the EIP-1967 slots are read: roles
 * (AccessControl) and upgrade rights that do not follow the owner must be checked on their own.
 */
export async function contractControl(client: PublicClient, vault: Address, contracts: Address[]) {
  const blockNumber = await client.getBlockNumber();
  const at = { blockNumber } as const;
  const list = await Promise.all(
    contracts.map(async (address) => {
      const [owner, pending, adminWord, beaconWord] = await Promise.all([
        maybe(client.readContract({ address, abi: ownableAbi, functionName: "owner", ...at })),
        maybe(client.readContract({ address, abi: ownableAbi, functionName: "pendingOwner", ...at })),
        client.getStorageAt({ address, slot: SLOT_ADMIN, ...at }),
        client.getStorageAt({ address, slot: SLOT_BEACON, ...at }),
      ]);
      const admin = slotAddress(adminWord);
      const beacon = slotAddress(beaconWord);
      const holder = admin ?? beacon;
      let proxy: { slot: "admin" | "beacon"; holder: Address; holderOwner?: Address; vaultHolds: boolean } | undefined;
      if (holder) {
        const holderOwner = isAddressEqual(holder, vault) ? vault : await maybe(client.readContract({ address: holder, abi: ownableAbi, functionName: "owner", ...at }));
        proxy = { slot: admin ? "admin" : "beacon", holder, holderOwner, vaultHolds: !!holderOwner && isAddressEqual(holderOwner, vault) };
      }
      const pendingOwner = pending && BigInt(pending) !== 0n ? pending : undefined;
      const held = !!owner && isAddressEqual(owner, vault) && (!pendingOwner || isAddressEqual(pendingOwner, vault)) && (!proxy || proxy.vaultHolds);
      return { address: getAddress(address), owner, pendingOwner, proxy, held };
    }),
  );
  return { vault, blockNumber, contracts: list };
}
