import { encodeFunctionData, getAddress, isAddressEqual, parseAbi, zeroAddress, type Address, type Hex, type PublicClient } from "viem";
import { callArgs, callSpec, type CallSpec, type CallStep } from "./callAdapter.ts";
import { revertData } from "./errors.ts";
import type { Call } from "./userop.ts";

/**
 * Creator fees of Pons v3 launches. The factory keeps one creator fee recipient per launch; each fee sweep credits the
 * recipient in the fee escrow, which pays a whole credit per asset with claim() (ETH) or claimToken(token). A vault
 * that is the recipient lets a keeper claim through a call adapter whose list is ponsClaimSpecs: the claims and nothing
 * else, so moving the recipient and the buyback switch stay on the vault's root path.
 */
export const ponsV3 = {
  factory: "0x134216dE473810945cD63d6c874e7a5c42E64ced",
  feeEscrow: "0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C",
} as const satisfies Record<string, Address>;

// getLaunchedToken returns 15 static words; wider types decode the same as the factory's own.
export const ponsV3FactoryAbi = parseAbi([
  "struct Launch { address token; address curve; address deployer; address creatorFeeRecipient; address pairToken; uint256 graduationThreshold; uint256 poolFee; int256 tickSpacing; uint256 creatorTaxBps; bool buybackEnabled; uint256 phase; uint256 sweptQuote; uint256 sweptTokens; uint256 sweptAt; bool exists; }",
  "function getLaunchedToken(address token) view returns (Launch)",
  "function hookOf(address token) view returns (address)",
  "function transferCreatorFeeRecipient(address token, address newRecipient)",
  "function setBuybackEnabled(address token, bool enabled)",
]);

export const ponsFeeEscrowAbi = parseAbi([
  "function claim() returns (uint256)",
  "function claimToken(address token) returns (uint256)",
  "function balanceOf(address recipient) view returns (uint256)",
  "function balanceOfToken(address recipient, address token) view returns (uint256)",
]);

export interface PonsLaunch {
  token: Address;
  /** The quote token; address zero for a launch quoted in ETH. */
  pairToken: Address;
  recipient: Address;
  hook: Address;
  buybackEnabled: boolean;
  poolFee: bigint;
  tickSpacing: bigint;
}

/** A launch as the Pons v3 factory lists it. Throws when the factory does not list `token`, and passes on any other error, such as the node not answering. */
export async function ponsLaunch(client: PublicClient, token: Address, blockNumber?: bigint): Promise<PonsLaunch> {
  const f = { address: ponsV3.factory, abi: ponsV3FactoryAbi } as const;
  const l = await client.readContract({ ...f, functionName: "getLaunchedToken", args: [token], blockNumber }).catch((e: unknown) => {
    const text = String((e as { shortMessage?: string }).shortMessage ?? (e as Error)?.message ?? e);
    if (revertData(e) !== undefined || /revert|returned no data/i.test(text)) return undefined;
    throw e;
  });
  if (!l?.exists) throw new Error(`${token} is not a Pons v3 launch`);
  const hook = await client.readContract({ ...f, functionName: "hookOf", args: [token], blockNumber });
  return { token: getAddress(token), pairToken: l.pairToken, recipient: l.creatorFeeRecipient, hook, buybackEnabled: l.buybackEnabled, poolFee: l.poolFee, tickSpacing: l.tickSpacing };
}

/** The assets a recipient of this launch can be credited, in the order of ponsClaimSpecs: ETH, the launch token, then an ERC-20 quote token. */
export function ponsAssets(launch: Pick<PonsLaunch, "token" | "pairToken">): Address[] {
  return isAddressEqual(launch.pairToken, zeroAddress) ? [zeroAddress, launch.token] : [zeroAddress, launch.token, launch.pairToken];
}

/** What the escrow holds for `recipient`, per asset. Credits are kept per recipient, across every launch it receives for. */
export async function ponsCredits(client: PublicClient, recipient: Address, assets: Address[], blockNumber?: bigint): Promise<{ asset: Address; amount: bigint }[]> {
  const e = { address: ponsV3.feeEscrow, abi: ponsFeeEscrowAbi } as const;
  return Promise.all(
    assets.map(async (asset) => ({
      asset,
      amount: isAddressEqual(asset, zeroAddress)
        ? await client.readContract({ ...e, functionName: "balanceOf", args: [recipient], blockNumber })
        : await client.readContract({ ...e, functionName: "balanceOfToken", args: [recipient, asset], blockNumber }),
    })),
  );
}

/** The recipient's call that points the launch's creator fees at `to`, such as a vault. A vault's root sends it the same way. */
export function ponsMoveFees(token: Address, to: Address): Call {
  return { to: ponsV3.factory, value: 0n, data: encodeFunctionData({ abi: ponsV3FactoryAbi, functionName: "transferCreatorFeeRecipient", args: [token, to] }) };
}

/** The recipient's call that turns the launch's Pons buyback on or off. */
export function ponsSetBuyback(token: Address, enabled: boolean): Call {
  return { to: ponsV3.factory, value: 0n, data: encodeFunctionData({ abi: ponsV3FactoryAbi, functionName: "setBuybackEnabled", args: [token, enabled] }) };
}

/**
 * The keeper's list for one launch: claim(), then claimToken(asset) with its argument fixed to the asset, for the
 * launch token and, for an ERC-20 quote, the quote token. Create it with createCallAdapter and turn every function on
 * with callAdapterSetup. The claims pay the vault only; nothing on the list sends anything out of it.
 */
export function ponsClaimSpecs(launch: Pick<PonsLaunch, "token" | "pairToken">): CallSpec[] {
  const [, ...tokens] = ponsAssets(launch);
  return [
    callSpec({ target: ponsV3.feeEscrow, signature: "claim()" }),
    ...tokens.map((t) => callSpec({ target: ponsV3.feeEscrow, signature: "claimToken(address)", rules: [{ arg: 0, check: "Equal", value: t }] })),
  ];
}

/**
 * The call steps that claim every credit above zero, for the list of ponsClaimSpecs (the escrow refuses a claim of
 * zero). An empty result means there is nothing to claim.
 */
export function ponsClaimSteps(launch: Pick<PonsLaunch, "token" | "pairToken">, credits: { asset: Address; amount: bigint }[]): CallStep[] {
  const assets = ponsAssets(launch);
  const steps: CallStep[] = [];
  assets.forEach((asset, spec) => {
    const c = credits.find((x) => isAddressEqual(x.asset, asset));
    if (!c || c.amount === 0n) return;
    steps.push({ spec, args: spec === 0 ? ("0x" as Hex) : callArgs("claimToken(address)", [asset]) });
  });
  return steps;
}
