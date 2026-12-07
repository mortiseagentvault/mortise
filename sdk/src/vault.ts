import { erc20Abi as viemErc20Abi, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";
import { factoryAbi, gateAbi, quantumLockAbi, rootValidatorAbi, routerAbi, subVaultsAbi, timelockAbi } from "./abis.ts";
import { lockStatus } from "./quantum.ts";
import { lockV2Status } from "./lockV2.ts";
import { ETH, external, lockSets, mortise } from "./addresses.ts";
import { encodeRoot, type Root, type RootMember } from "./root.ts";
import { MODULE_TYPE } from "./userop.ts";
import { accountAbi } from "./abis.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

/** The address the vault for this root and salt has, whether or not it exists yet. */
export function predictVault(client: PublicClient, root: Root, salt: bigint): Promise<Address> {
  return client.readContract({ address: mortise.factory, abi: factoryAbi, functionName: "predictVault", args: [encodeRoot(root), salt] });
}

/** Creates the vault in an ordinary transaction; anyone can pay for it. Returns its address. */
export async function createVault(client: PublicClient, wallet: Wallet, root: Root, salt: bigint): Promise<Address> {
  const vault = await predictVault(client, root, salt);
  const hash = await wallet.writeContract({ address: mortise.factory, abi: factoryAbi, functionName: "createVault", args: [encodeRoot(root), salt] });
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`createVault reverted in ${hash}`);
  return vault;
}

/**
 * Deposits through the deposit router, which takes the fee and counts the vault's limit. A plain transfer to
 * the vault also works but is not counted and pays no fee. For a token, approves the router for the amount first.
 */
export async function deposit(client: PublicClient, wallet: Wallet, vault: Address, token: Address, amount: bigint): Promise<Hex> {
  if (token === ETH) {
    const hash = await wallet.writeContract({ address: mortise.router, abi: routerAbi, functionName: "depositETH", args: [vault], value: amount });
    await mustSucceed(client, hash);
    return hash;
  }
  const approve = await wallet.writeContract({ address: token, abi: viemErc20Abi, functionName: "approve", args: [mortise.router, amount] });
  await mustSucceed(client, approve);
  const hash = await wallet.writeContract({ address: mortise.router, abi: routerAbi, functionName: "deposit", args: [vault, token, amount] });
  await mustSucceed(client, hash);
  return hash;
}

async function mustSucceed(client: PublicClient, hash: Hex) {
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(`transaction ${hash} reverted`);
}

/** What the router would take as fee and count toward the vault's limit for a deposit. */
export async function depositQuote(client: PublicClient, vault: Address, token: Address, amount: bigint) {
  const [feeBps, capUsd, received] = await Promise.all([
    client.readContract({ address: mortise.router, abi: routerAbi, functionName: "feeBps" }),
    client.readContract({ address: mortise.router, abi: routerAbi, functionName: "capUsd" }),
    client.readContract({ address: mortise.router, abi: routerAbi, functionName: "depositedUsd", args: [vault] }),
  ]);
  const fee = (amount * feeBps) / 10_000n;
  const net = amount - fee;
  // As the router counts it: the value of what reaches the vault, and only while a cap is set.
  const usdValue = capUsd === 0n ? 0n : await client.readContract({ address: mortise.router, abi: routerAbi, functionName: "valueOf", args: [token, net] });
  return { fee, net, usdValue, capUsd, receivedUsd: received, fitsCap: usdValue === 0n || received + usdValue <= capUsd };
}

/**
 * Guardian side of recovery: a guardian approves replacing the vault's root with `next`. Once the threshold of
 * guardians approve the same root, the delay starts (RecoveryReady); the root can cancel it until then.
 */
export async function approveRecovery(client: PublicClient, guardian: Wallet, vault: Address, next: Root): Promise<Hex> {
  return send(client, guardian, "approveRecovery", [vault, encodeRoot(next)]);
}

/** Applies an approved recovery once its delay has passed; anyone may send it. */
export async function executeRecovery(client: PublicClient, wallet: Wallet, vault: Address, next: Root): Promise<Hex> {
  return send(client, wallet, "executeRecovery", [vault, encodeRoot(next)]);
}

async function send(client: PublicClient, wallet: Wallet, functionName: "approveRecovery" | "executeRecovery", args: readonly [Address, Hex]): Promise<Hex> {
  const { request } = await client.simulateContract({ account: wallet.account, address: mortise.rootValidator, abi: rootValidatorAbi, functionName, args });
  const hash = await wallet.writeContract(request);
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${functionName} reverted in ${hash}`);
  return hash;
}

/**
 * One look at a vault: its root, recovery, modules and pause state. For a vault under a quantum lock (`kind`
 * "quantum"), root, recovery and paymaster-only mode are the lock's, and `quantum` adds the lock's status: with
 * `version` 1 its HSS key (`key`), with `version` 2 its post-quantum keys (`keys`) and any pending key change.
 */
export async function vaultStatus(client: PublicClient, vault: Address) {
  const code = await client.getCode({ address: vault });
  if (!code || code === "0x") return { exists: false as const, vault };
  const v2 = await lockV2Status(client, vault);
  const v1 = v2.installed ? undefined : await lockStatus(client, vault);
  const quantum = v2.installed ? { version: 2 as const, ...v2 } : v1!.installed ? { version: 1 as const, ...v1! } : undefined;
  const set = v2.installed ? lockSets.v2 : lockSets.v1;
  const timelockAt = quantum ? set.timelock : mortise.timelock;
  const L = { address: set.lock, abi: quantumLockAbi } as const;
  const V = { address: mortise.rootValidator, abi: rootValidatorAbi } as const;
  const [rootOf, guardians, paymasterOnly] = quantum
    ? await Promise.all([
        client.readContract({ ...L, functionName: "rootOf", args: [vault] }),
        client.readContract({ ...L, functionName: "guardiansOf", args: [vault] }),
        client.readContract({ ...L, functionName: "isPaymasterOnly", args: [vault] }),
      ])
    : await Promise.all([
        client.readContract({ ...V, functionName: "rootOf", args: [vault] }),
        client.readContract({ ...V, functionName: "guardiansOf", args: [vault] }),
        client.readContract({ ...V, functionName: "isPaymasterOnly", args: [vault] }),
      ]);
  const [gateInstalled, paused, pauser, hook, timelockDelay, liveParent, childCount, subVaultParent] = await Promise.all([
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "installed", args: [vault] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isPaused", args: [vault] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "pauser", args: [vault] }),
    client.readContract({ address: vault, abi: [{ type: "function", name: "getActiveHook", inputs: [], outputs: [{ type: "address" }], stateMutability: "view" }], functionName: "getActiveHook" }),
    client.readContract({ address: timelockAt, abi: timelockAbi, functionName: "delayOf", args: [vault] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "liveParent", args: [vault] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "childCount", args: [vault] }),
    client.readContract({ address: mortise.subVaults, abi: subVaultsAbi, functionName: "parentOf", args: [vault] }),
  ]);
  const [members, threshold] = rootOf;
  const [guardianList, guardianThreshold, recoveryDelay] = guardians;
  const isInstalled = (type: bigint, module: Address) =>
    client.readContract({ address: vault, abi: accountAbi, functionName: "isModuleInstalled", args: [type, module, "0x"] });
  const [subVaults, signer] = await Promise.all([
    isInstalled(MODULE_TYPE.executor, mortise.subVaults),
    isInstalled(MODULE_TYPE.validator, quantum ? set.signer : mortise.signer),
  ]);
  const rootMembers: RootMember[] = members.map((m) =>
    m.keyType === 1 ? { type: "ecdsa", signer: m.signer } : { type: "passkey", x: m.x, y: m.y },
  );
  return {
    exists: true as const,
    vault,
    kind: quantum ? ("quantum" as const) : ("ecdsa" as const),
    quantum,
    root: { members: rootMembers, threshold: Number(threshold) } satisfies Root,
    recovery: { guardians: guardianList, threshold: guardianThreshold, delay: recoveryDelay },
    paymasterOnly,
    gate: { installed: gateInstalled, paused, pauser },
    hook,
    timelock: { installed: hook.toLowerCase() === timelockAt.toLowerCase(), address: timelockAt, delay: timelockDelay },
    // `parent` is the Gate's family link (family transfers); `controller` is the sub-vault parent whose root
    // runs this vault through MortiseSubVaults, set when the vault was created and kept after an unlink.
    family: { parent: liveParent === ETH ? undefined : liveParent, controller: subVaultParent === ETH ? undefined : subVaultParent, children: childCount },
    modules: { subVaults, signer },
    ethBalance: await client.getBalance({ address: vault }),
    entryPointDeposit: await client.readContract({
      address: external.entryPoint,
      abi: [{ type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" }],
      functionName: "balanceOf",
      args: [vault],
    }),
  };
}
