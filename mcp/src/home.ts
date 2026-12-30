// An agent that starts with no vault: MORTISE_HOME is a directory only its user can read, holding the agent's key
// (agent.key) and what the server knows of its vault (home.json). In setup mode the agent makes its key, asks its
// owner for a vault through a signed link, and finds the vault the owner made from it; the server then switches to
// the work tools, and later starts read the vault from home.json.
import { randomBytes } from "node:crypto";
import { closeSync, existsSync, fsyncSync, mkdirSync, openSync, renameSync, rmSync, statSync, writeSync } from "node:fs";
import { join, resolve } from "node:path";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { createPublicClient, createWalletClient, encodeFunctionData, formatEther, getAddress, http, isHex, parseEther, zeroAddress, type Address, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  REQUEST_FIND_WINDOW,
  bellwetherGuardAbi,
  createLockV2Vault,
  createTank,
  external,
  fillTank,
  findRequestVaults,
  gate,
  gateAbi,
  generateQuantumPhrase,
  initIndex,
  lockSets,
  lockV2,
  lockV2Timelock,
  mortise,
  pauseGuard,
  predictLockV2Vault,
  quantumLockV2Abi,
  requestPlugCalls,
  requestSecret,
  robinhood,
  safe7579Abi,
  tank,
  tankStatus,
  timelockAbi,
  vaultStatus,
  type Call,
} from "@mortiseagentvault/sdk";
import { configFromEnv, connect, readPrivateFile } from "./config.ts";
import { SERVER_INFO, addWorkTools, explain } from "./server.ts";
import { checkPlugs, plugSchema, vaultRequest, vaultRequestInput } from "./requests.ts";
import { addOwnerTools, loadOwner, ownerFiles, runRoot, writePrivate } from "./owner.ts";

/** A request still waiting: its secret, when it was signed, and the owner's wallet when the agent named one. */
interface Pending {
  secret: Hex;
  issuedAt: number;
  owner: Address | null;
}
/**
 * What home.json holds: the vault once found, and the requests still waiting. On the owner path the agent works
 * through a lease in its owner's vault; on the self-run path it holds the root and names its key in the Gate itself,
 * and `human` is the wallet that guards the vault.
 */
interface HomeState {
  vault?: Address;
  lease?: Address;
  mode?: "owner" | "self";
  human?: Address;
  pending: Pending[];
}

// A link can be opened until it expires; the vault made from it lands a little later at most.
const PENDING_FOR = REQUEST_FIND_WINDOW;
const ADDRESS = /^0x[0-9a-fA-F]{40}$/;

export const homeFiles = (home: string) => ({ dir: resolve(home), key: join(resolve(home), "agent.key"), state: join(resolve(home), "home.json"), credit: join(resolve(home), "credit") });

/** The home directory, made if missing; refused when another user owns it or can read it. */
function ensureHome(home: string) {
  const { dir } = homeFiles(home);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const st = statSync(dir);
  if (!st.isDirectory()) throw new Error(`MORTISE_HOME ${dir} is not a directory`);
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) throw new Error(`MORTISE_HOME ${dir} belongs to another user`);
  if ((st.mode & 0o077) !== 0) throw new Error(`MORTISE_HOME ${dir} is open to other users; use a directory only you can read (chmod 700)`);
  return dir;
}

function readState(home: string): HomeState {
  const { state } = homeFiles(home);
  if (!existsSync(state)) return { pending: [] };
  const raw = JSON.parse(readPrivateFile(state, "home.json")) as Partial<HomeState>;
  const out: HomeState = { pending: [] };
  const bad = () => new Error("home.json in MORTISE_HOME does not hold a vault this server made or found; fix or remove the file");
  if (raw.mode === "self") {
    if (typeof raw.vault !== "string" || typeof raw.human !== "string" || !ADDRESS.test(raw.vault) || !ADDRESS.test(raw.human)) throw bad();
    out.mode = "self";
    out.vault = getAddress(raw.vault);
    out.human = getAddress(raw.human);
  } else if (raw.vault !== undefined || raw.lease !== undefined) {
    if (typeof raw.vault !== "string" || typeof raw.lease !== "string" || !ADDRESS.test(raw.vault) || !ADDRESS.test(raw.lease)) throw bad();
    out.mode = "owner";
    out.vault = getAddress(raw.vault);
    out.lease = getAddress(raw.lease);
  }
  for (const p of Array.isArray(raw.pending) ? raw.pending : []) {
    if (typeof p?.secret !== "string" || !/^0x[0-9a-f]{64}$/.test(p.secret) || !Number.isSafeInteger(p.issuedAt)) continue;
    const owner = typeof p.owner === "string" && ADDRESS.test(p.owner) ? getAddress(p.owner) : null;
    out.pending.push({ secret: p.secret as Hex, issuedAt: p.issuedAt, owner });
  }
  return out;
}

/** Replaces home.json in one step: written to a new file with a random name first, then renamed over it. */
function writeState(home: string, s: HomeState) {
  const { state } = homeFiles(home);
  const tmp = `${state}.${randomBytes(8).toString("hex")}.tmp`;
  try {
    const fd = openSync(tmp, "wx", 0o600);
    try {
      writeSync(fd, JSON.stringify(s, null, 2) + "\n");
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    renameSync(tmp, state);
  } catch (err) {
    rmSync(tmp, { force: true });
    throw err;
  }
}

/** The agent's key from MORTISE_HOME, or undefined before mortise_setup_keys made it. */
function readKey(home: string): Hex | undefined {
  const { key } = homeFiles(home);
  if (!existsSync(key)) return undefined;
  const k = readPrivateFile(key, "agent.key");
  const hex = (k.startsWith("0x") ? k : `0x${k}`) as Hex;
  if (!isHex(hex) || hex.length !== 66) throw new Error("agent.key in MORTISE_HOME must hold a 32-byte hex private key");
  return hex;
}

/** What the work tools take from MORTISE_HOME, whichever way the vault came to be: the agent's key and its credit. */
const workEnv = (env: NodeJS.ProcessEnv, home: string): NodeJS.ProcessEnv => ({
  ...env,
  MORTISE_CREDIT_DIR: env.MORTISE_CREDIT_DIR ?? homeFiles(home).credit,
  MORTISE_AGENT_KEY_FILE: homeFiles(home).key,
});

/** The environment the work tools start from, when home.json names a vault; else undefined (setup mode). */
export function homeWorkEnv(env: NodeJS.ProcessEnv): { env: NodeJS.ProcessEnv; human?: Address } | undefined {
  const home = env.MORTISE_HOME!;
  ensureHome(home);
  const s = readState(home);
  if (s.mode === "self") return { env: { ...workEnv(env, home), MORTISE_VAULT: s.vault }, human: s.human };
  if (!s.vault || !s.lease) return undefined;
  return { env: { ...workEnv(env, home), MORTISE_VAULT: s.vault, MORTISE_LEASE: s.lease } };
}

/** Whether the owner's tools are on: MORTISE_OWNER_TOOLS=off keeps an agent that only works from ever using the root. */
export const ownerToolsOn = (env: NodeJS.ProcessEnv) => (env.MORTISE_OWNER_TOOLS ?? "on").trim().toLowerCase() !== "off";

const json = (value: unknown) => JSON.stringify(value, (_, v) => (typeof v === "bigint" ? v.toString() : v), 2);
const nowSec = () => Math.floor(Date.now() / 1000);

/** The setup tools; when the vault is found, the work tools replace them on the same server. */
export function createSetupServer(env: NodeJS.ProcessEnv, rpcUrl: string, hide: (s: string) => string) {
  const home = env.MORTISE_HOME!;
  const server = new McpServer({ ...SERVER_INFO });
  const client = createPublicClient({ chain: robinhood, transport: http(rpcUrl, { retryCount: 2, retryDelay: 500, timeout: 10_000 }) });
  const ok = (value: unknown) => ({ content: [{ type: "text" as const, text: hide(json(value)) }] });
  const fail = (err: unknown) => ({ content: [{ type: "text" as const, text: hide(explain(err)) }], isError: true });
  // The setup tools run one at a time: each reads home.json and writes it back.
  let turn: Promise<unknown> = Promise.resolve();
  const run = <T>(fn: () => Promise<T>) => {
    const next = turn.then(fn);
    turn = next.catch(() => undefined);
    return next.then(ok, fail);
  };
  let switched = false;

  const keys = server.registerTool(
    "mortise_setup_keys",
    {
      title: "Make the agent's key",
      description:
        "Makes this agent's own key in MORTISE_HOME (agent.key, readable by this user only) and returns its address. If the key exists, returns its address and changes nothing; it never replaces a key. The key never leaves the file and is never shown. The agent sends its own transactions with it, so it needs a little ETH on Robinhood Chain for gas: ask the owner to send some to the address.",
      inputSchema: {},
    },
    () =>
      run(async () => {
        const dir = ensureHome(home);
        let key = readKey(home);
        const created = !key;
        if (!key) {
          key = generatePrivateKey();
          const fd = openSync(homeFiles(home).key, "wx", 0o600);
          try {
            writeSync(fd, key + "\n");
            fsyncSync(fd);
          } finally {
            closeSync(fd);
          }
        }
        return {
          agent: privateKeyToAccount(key).address,
          created,
          home: dir,
          next: "Ask the owner to send a little ETH to this address for gas, and for the address of the wallet they will own the vault with; then make a vault request with mortise_request_vault.",
        };
      }),
  );

  const request = server.registerTool(
    "mortise_request_vault",
    {
      title: "Ask the owner for a vault",
      description:
        "Makes a link for the owner to open in the Mortise app on a computer with their wallet. The app creates a vault whose root is the owner's wallet plus a post-quantum key from a new 24-word phrase the owner writes down, with guardians the owner picks; this agent works in it through a lease, limited to the adapter, market and cap asked for here. Give the owner's wallet when known: only a vault whose root is that wallet is then taken. The link is signed with this agent's key, carries a secret that ties the vault's lease to it, and expires after 7 days. Only the owner can create the vault; this agent never holds its root. When the owner says it is done, call mortise_find_vault.",
      inputSchema: vaultRequestInput,
    },
    (input) =>
      run(async () => {
        if (switched) throw new Error("this agent works in its vault already; use the work tools");
        const key = readKey(home);
        if (!key) throw new Error("no agent key yet: call mortise_setup_keys first");
        const s = readState(home);
        if (s.vault) throw new Error(`this agent already works in vault ${s.vault}`);
        const r = await vaultRequest(privateKeyToAccount(key), input as never, requestSecret());
        // Every request still in date stays findable: the owner may open any of them.
        const now = nowSec();
        const open = s.pending.filter((p) => now - p.issuedAt <= PENDING_FOR);
        if (open.length >= 50) throw new Error("50 vault requests are still open; wait for one to be used or to expire");
        s.pending = [...open, { secret: r.request.lease.secret, issuedAt: r.request.issuedAt, owner: r.request.owner }];
        writeState(home, s);
        return {
          link: r.link,
          expiresAt: r.expiresAt,
          // The secret stays in the link and in MORTISE_HOME only.
          request: { ...r.request, lease: { step: r.request.lease.step, ahead: r.request.lease.ahead } },
          forTheOwner:
            "Open this link on a computer with your wallet. The app fills in what the agent asked for; check each value, write down the new backup phrase, choose your guardians, then sign. Tell the agent when the vault is created. Keep the link to yourself: it carries a secret.",
        };
      }),
  );

  const find = server.registerTool(
    "mortise_find_vault",
    {
      title: "Find the vault the owner made",
      description:
        "Looks on chain for the vault the owner created from one of this agent's requests: a lease made for this agent's key whose number follows from the request's secret and the vault's address, made while the request was open, that the vault's Gate names, in a vault whose root is the owner's wallet alone when the request named one. When exactly one is found, it is kept in MORTISE_HOME and the work tools (mortise_permissions, mortise_execute and the rest) replace the setup tools. If more than one is found, do not choose: show them to the owner, ask which is theirs and call again with it. If the MCP client does not show the work tools, restart the server: it starts in work mode from MORTISE_HOME.",
      inputSchema: { vault: z.string().regex(ADDRESS).optional().describe("Only when more than one vault was found: the one the owner says is theirs") },
    },
    ({ vault }) =>
      run(async () => {
        if (switched) throw new Error("the vault is found already; use the work tools");
        const key = readKey(home);
        if (!key) throw new Error("no agent key yet: call mortise_setup_keys first");
        const agent = privateKeyToAccount(key).address;
        const now = nowSec();
        const pending = readState(home).pending.filter((p) => now - p.issuedAt <= PENDING_FOR);
        if (pending.length === 0) throw new Error("no vault request is waiting: make one with mortise_request_vault");
        const found = await findRequestVaults(client as never, agent, pending);
        if (found.length === 0) return { found: false, note: "No vault yet: the owner has not created it from the link, or its transaction is not in a block yet. Ask again later." };
        const pick = vault ? found.filter((x) => x.vault.toLowerCase() === vault.toLowerCase()) : found;
        if (pick.length !== 1) {
          return {
            found: false,
            vaults: found,
            note: vault
              ? "That vault is not among those found."
              : "More than one vault was made for this agent from its requests. Do not choose one yourself: show these to the owner, ask which vault and root wallet are theirs, and call again with that vault.",
          };
        }
        const chosen = pick[0]!;
        const work = { ...workEnv(env, home), MORTISE_VAULT: chosen.vault, MORTISE_LEASE: chosen.lease };
        // Checks the key against the vault's root and guardians, and the lease against the key, before anything is kept.
        const connection = await connect(configFromEnv(work));
        addWorkTools(server, connection, hide);
        switched = true;
        keys.remove();
        request.remove();
        find.remove();
        create.remove();
        try {
          writeState(home, { vault: chosen.vault, lease: chosen.lease, mode: "owner", pending: [] });
        } catch (err) {
          throw new Error(`the work tools are on for this session, but home.json could not be written (${explain(err)}); fix MORTISE_HOME before the server restarts, or it starts in setup mode again`);
        }
        return {
          found: true,
          vault: chosen.vault,
          lease: chosen.lease,
          rootWallets: chosen.rootWallets,
          agent,
          note: "Kept in MORTISE_HOME. The work tools are on now; if the MCP client does not list them, restart the server. Check the agent's limits with mortise_permissions.",
        };
      }),
  );

  const create = server.registerTool(
    "mortise_create_vault",
    {
      title: "Create a self-run vault",
      description:
        "The self-run path, for an agent that must run with no owner at hand: this agent creates a Lock v2 vault and holds its root (a wallet key and a post-quantum phrase kept in MORTISE_HOME, never shown). The human's wallet becomes the vault's guardian (it can replace the agent's keys after the recovery delay), a watcher that can pause the agent at once, and the one wallet funds can go to at once. A timelock goes on last: after it, every widening (higher cap, new adapter, new floor) waits timelockDays, while tightening, pausing and sending to the human run at once. The agent's own key works in the vault through the Gate, within the caps set here. Call first without confirm to see the plan and the ETH it needs on the agent's key (this already makes the root's keys in MORTISE_HOME, as the vault's address comes from them); call again with confirm true to create it. If a step fails, call again with the same settings: it continues where it stopped. Prefer mortise_request_vault when an owner can sign.",
      inputSchema: {
        human: z.string().regex(ADDRESS).describe("The human's wallet: guardian, pause watcher and the one destination for funds"),
        plugs: z.array(plugSchema).max(4).default([]).describe("Adapters this agent may use from the start, with markets, caps and floors"),
        bellwether: z.union([z.literal(0), z.literal(1), z.literal(2)]).default(0).describe("0 stays out of Bellwether; 1 or 2 lets the quantum signal pause the vault at that level"),
        timelockDays: z.number().int().min(14).max(30).default(14).describe("How long a widening waits; longer than the recovery delay so the guardian always acts first"),
        recoveryDays: z.number().int().min(7).max(29).default(7).describe("How long a recovery by the guardian waits"),
        tankEth: z.string().regex(/^\d+(\.\d{1,18})?$/).refine((v) => Number(v) > 0, "the tank needs some ETH").default("0.01").describe("ETH put in the gas tank that pays the vault's root operations (at most 0.005 ETH per operation and 0.02 a day)"),
        confirm: z.boolean().default(false).describe("false shows the plan; true creates the vault"),
      },
    },
    (input) =>
      run(async () => {
        if (switched) throw new Error("this agent works in its vault already");
        if (input.recoveryDays >= input.timelockDays) throw new Error("recoveryDays must be shorter than timelockDays, so the guardian can replace stolen keys before a scheduled change runs");
        const key = readKey(home);
        if (!key) throw new Error("no agent key yet: call mortise_setup_keys first");
        const s = readState(home);
        if (s.vault) throw new Error(`this agent already works in vault ${s.vault}`);
        const human = getAddress(input.human);
        const work = privateKeyToAccount(key);
        if (human === work.address) throw new Error("the human's wallet must be another wallet than this agent's key");
        const f = ownerFiles(home);
        if (!existsSync(f.root)) writePrivate(f.root, generatePrivateKey() + "\n");
        if (!existsSync(f.phrase)) writePrivate(f.phrase, generateQuantumPhrase() + "\n");
        const o = loadOwner(home);
        if (human === o.account.address) throw new Error("the human's wallet must not be the vault's root key");
        const vault = await predictLockV2Vault(client as never, o.root, 0n);
        // The timelock refuses these as destinations, so the human's wallet must be none of them.
        const T = { address: mortise.lockV2Timelock, abi: timelockAbi } as const;
        const fixed = await Promise.all((["GATE", "ROOT_VALIDATOR", "ENTRY_POINT", "SUB_VAULTS", "SIGNER"] as const).map((functionName) => client.readContract({ ...T, functionName })));
        if ([zeroAddress, vault, mortise.lockV2Timelock, external.safe7579, ...fixed].some((a) => getAddress(a) === human)) {
          throw new Error("the human's wallet must be a wallet, not the vault or one of Mortise's contracts");
        }
        const prefund = parseEther("0.003");
        // The agent key's own transactions (the vault, its tank, the setup and the timelock install, about 10M gas in
        // all), priced at today's fees with room; at least 0.0005 ETH.
        const fees = await client.estimateFeesPerGas();
        const ownGas = (n: bigint) => (n > parseEther("0.0005") ? n : parseEther("0.0005"));
        const own = ownGas(15_000_000n * fees.maxFeePerGas);
        const fill = parseEther(input.tankEth);
        const plugs = input.plugs.length ? checkPlugs(vault, work.address, input.plugs as never) : [];
        const plan = {
          vault,
          root: o.account.address,
          agent: work.address,
          human,
          timelockDays: input.timelockDays,
          recoveryDays: input.recoveryDays,
          bellwether: input.bellwether,
          adapters: plugs.map((p) => p.adapter),
          needsOnAgentKey: `${formatEther(prefund + fill + own)} ETH (vault gas ${formatEther(prefund)}, tank ${input.tankEth}, the agent's own transactions up to ${formatEther(own)})`,
        };
        // The settings a creation started with, kept until it ends: a later call that finishes it must use the same.
        const settings = JSON.stringify({ human, plugs: input.plugs, bellwether: input.bellwether, timelockDays: input.timelockDays, recoveryDays: input.recoveryDays, tankEth: input.tankEth });
        const started = existsSync(f.create) ? readPrivateFile(f.create, "create.json").trim() : undefined;
        const st = await vaultStatus(client as never, vault);
        if (st.exists && started === undefined && (await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isPaymasterOnly", args: [vault] }))) {
          // A setup that went this far without its settings file: the guardian on chain must be this human.
          const [guardians] = await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "guardiansOf", args: [vault] });
          if (guardians.length !== 1 || getAddress(guardians[0]!) !== human) throw new Error(`vault ${vault} was set up for another human wallet; give the same one to finish it`);
        }
        const other = st.exists && started !== undefined && started !== settings;
        if (other) {
          const was = JSON.parse(started!);
          if (input.confirm) throw new Error(`a creation with other settings is under way: call again with these settings to finish it: ${JSON.stringify(was)}`);
          return { plan, warning: `a creation is under way with other settings; finishing it takes these: ${JSON.stringify(was)}` };
        }
        if (!input.confirm) return { plan, next: "Check the plan with the human, then call again with confirm true." };
        const wallet = createWalletClient({ account: work, chain: robinhood, transport: http(rpcUrl, { retryCount: 2, retryDelay: 500, timeout: 30_000 }) });
        const balance = await client.getBalance({ address: work.address });
        if (!st.exists && balance < prefund + fill + own) throw new Error(`the agent's key ${work.address} holds ${formatEther(balance)} ETH; it needs ${plan.needsOnAgentKey}`);
        if (started !== settings) writePrivate(f.create, settings + "\n", true);
        // Each step checks the chain first, so a call after a failure picks up where the last one stopped.
        if (!st.exists) await createLockV2Vault(client as never, wallet as never, o.root, 0n);
        await initIndex(o.keys.hss!.store, { contract: vault }).catch((e: Error) => {
          if (!/already has an index record/.test(e.message)) throw e;
        });
        if (!(await tankStatus(client as never, vault, lockSets.v2)).exists) await createTank(client as never, wallet as never, vault, lockSets.v2);
        const paymasterOnly = await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isPaymasterOnly", args: [vault] });
        const hook = await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" });
        const locked = hook.toLowerCase() === mortise.lockV2Timelock.toLowerCase();
        if (!paymasterOnly) {
          // The vault pays the gas of its own setup; afterwards only the tank pays.
          const have = await client.getBalance({ address: vault });
          if (have < prefund) await client.waitForTransactionReceipt({ hash: await wallet.sendTransaction({ to: vault, value: prefund - have }) });
          const until = (await client.getBlock()).timestamp + 365n * 86_400n;
          const calls: Call[] = [
            tank.setLimits(parseEther("0.005"), parseEther("0.02"), lockSets.v2),
            lockV2.setGuardians([human], 1n, BigInt(input.recoveryDays) * 86_400n),
            gate.setPauser(mortise.pauseGuard),
            pauseGuard.setWatcher(human, true),
            ...(input.bellwether
              ? [pauseGuard.setWatcher(mortise.bellwetherGuard, true), { to: mortise.bellwetherGuard, value: 0n, data: encodeFunctionData({ abi: bellwetherGuardAbi, functionName: "setLevel", args: [input.bellwether] }) }]
              : []),
            gate.setAgent(work.address, until),
          ];
          for (const p of plugs) calls.push(...(await requestPlugCalls(client as never, work.address, p)));
          calls.push(lockV2.setPaymasterOnly(true));
          await runRoot({ client, wallet, vault } as never, o, { kind: "execute", calls }, false);
        }
        if (!locked) {
          const t = await tankStatus(client as never, vault, lockSets.v2);
          if (t.exists && t.deposit < fill) await fillTank(client as never, wallet as never, vault, fill - t.deposit, lockSets.v2);
          await runRoot({ client, wallet, vault } as never, o, lockV2Timelock.install(input.timelockDays * 86_400, [human]));
        }
        const agentUntil = Number(await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, work.address] }));
        const connection = await connect(configFromEnv({ ...workEnv(env, home), MORTISE_VAULT: vault }));
        addWorkTools(server, connection, hide, { selfRun: true });
        if (ownerToolsOn(env)) addOwnerTools(server, connection, home, human, hide);
        switched = true;
        keys.remove();
        request.remove();
        find.remove();
        create.remove();
        writeState(home, { vault, mode: "self", human, pending: [] });
        rmSync(f.create, { force: true });
        return {
          created: true,
          ...plan,
          agentUntil: new Date(agentUntil * 1000).toISOString(),
          note: "The vault is set up and the timelock is on. Tell the human its address and that their wallet is its guardian and watcher. The work and owner tools are on now. This agent's key works in the vault until agentUntil: renew it with mortise_limits well before then, as a renewal waits for the timelock.",
        };
      }),
  );
  return server;
}
