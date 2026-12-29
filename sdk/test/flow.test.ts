// End-to-end flows against the live Mortise contracts on a mainnet fork. Nothing here is mocked: the vaults,
// the Gate, the adapters, Uniswap and the EntryPoint are the deployed contracts.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { readFileSync } from "node:fs";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { encodeAbiParameters, keccak256, parseEther, toHex, type Address, type Hex } from "viem";
import {
  ETH,
  NEVER,
  actions,
  buildRootOp,
  createVault,
  deposit,
  depositQuote,
  ecdsaRootSigner,
  encodePasskeySignature,
  encodeRootCall,
  erc20Abi,
  executeActions,
  creditPool,
  external,
  gate,
  gateAbi,
  markets,
  moduleState,
  morphoMarketId,
  mortise,
  mortiseErrorName,
  opId,
  permissions,
  planAction,
  poolId,
  predictVault,
  rateOf,
  root as rootCalls,
  sendUserOpDirect,
  simulateActions,
  simulateRootCall,
  singleKeyRoot,
  subVaults,
  subVaultsAbi,
  timelock,
  timelockAbi,
  transferAbi,
  acrossAbi,
  triggerModule,
  vaultStatus,
  funds,
  RootCallError,
  sendActions,
  type Root,
  type RootCall,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const USDE: Address = "0x5d3a1Ff2b6BAb83b63cd9AD0787074081a52ef34";
const WETH_USDG_V3: Address = "0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca";
const DAY = 86_400n;

let f: Awaited<ReturnType<typeof startFork>>;
before(async () => {
  f = await startFork();
});
after(() => f?.stop());

const now = async () => (await f.client.getBlock()).timestamp;
const balanceOf = (token: Address, who: Address) =>
  f.client.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [who] });

/** Builds, signs and sends a root userOp from the first anvil account, which acts as bundler. */
async function rootOp(vault: Address, call: RootCall, r: Root, signers: RootKeySigner[], extra: Partial<Parameters<typeof buildRootOp>[3]> = {}) {
  const op = await buildRootOp(f.client, vault, call, { root: r, signers, ...extra });
  return sendUserOpDirect(f.client, f.wallets[0]!, op);
}

// Shared by the tests below.
let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;

test("addresses match deployments/4663.json", () => {
  const d = JSON.parse(readFileSync(new URL("../../deployments/4663.json", import.meta.url), "utf8"));
  const { credit, ...rest } = mortise;
  for (const [name, address] of Object.entries(rest)) assert.equal(address, d.contracts[name], name);
  assert.equal(credit, d.privateCredit.contracts.adapter.address);
  assert.equal(creditPool.address, d.privateCredit.contracts.pool.address);
  assert.equal(creditPool.fromBlock, d.privateCredit.contracts.pool.block);
  assert.equal(creditPool.server, d.privateCredit.url);
  assert.deepEqual([creditPool.cap, creditPool.limit], [BigInt(d.privateCredit.terms.cap), BigInt(d.privateCredit.terms.limit)]);
  assert.equal(external.safe7579, d.safe7579);
});

test("first userOp creates the vault and sets an agent up", async () => {
  const [owner, agent] = [f.accounts[1]!, f.accounts[2]!];
  ownerRoot = singleKeyRoot(owner.address);
  ownerSigner = ecdsaRootSigner(0, owner);
  vault = await predictVault(f.client, ownerRoot, 1n);
  assert.equal(await f.client.getCode({ address: vault }), undefined);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.05") });

  const until = (await now()) + DAY;
  const res = await rootOp(
    vault,
    {
      kind: "execute",
      calls: [
        gate.setAgent(agent.address, until),
        gate.setAdapterAccess(agent.address, mortise.weth, true),
        gate.setMarket(mortise.weth, markets.weth(), true),
        gate.setCap(agent.address, ETH, parseEther("0.01"), DAY),
        gate.setAdapterAccess(agent.address, mortise.uniswapV3, true),
        gate.setMarket(mortise.uniswapV3, markets.uniswapV3Pool(WETH_USDG_V3), true),
        gate.setCap(agent.address, external.weth, parseEther("0.01"), DAY),
        // At least 1 USDG per WETH: a floor that any real price clears.
        gate.setMinRate(external.weth, USDG, rateOf(10n ** 18n, 10n ** 6n)),
      ],
    },
    ownerRoot,
    [ownerSigner],
    { create: { salt: 1n } },
  );
  assert.equal(res.success, true, `userOp failed: ${res.revertReason}`);

  const s = await vaultStatus(f.client, vault);
  assert.equal(s.exists, true);
  if (!s.exists) return;
  assert.deepEqual(s.root.members, [{ type: "ecdsa", signer: owner.address }]);
  assert.equal(s.gate.installed, true);
  assert.equal(s.timelock.installed, false);
  const p = await permissions(f.client, vault, agent.address, { adapters: [mortise.weth], tokens: [ETH] });
  assert.equal(p.live, true);
  assert.equal(p.until, until);
  assert.equal(p.caps[0]!.left, parseEther("0.01"));
});

test("the agent wraps ETH and swaps on Uniswap v3 inside its caps", async () => {
  const agentWallet = f.wallets[2]!;
  await executeActions(f.client, agentWallet, vault, [actions.weth({ wrap: true, amount: parseEther("0.002") })]);
  assert.equal(await balanceOf(external.weth, vault), parseEther("0.002"));

  const swap = actions.uniswapV3Swap({ tokenIn: external.weth, tokenOut: USDG, fee: 100, amountIn: parseEther("0.001"), amountOutMinimum: 0n });
  const plan = await planAction(f.client, vault, swap);
  assert.equal(plan.market, markets.uniswapV3Pool(WETH_USDG_V3));
  const r = await executeActions(f.client, agentWallet, vault, [swap]);
  assert.equal(r.executed.length, 1);
  assert.ok((await balanceOf(USDG, vault)) > 0n, "received USDG");

  const p = await permissions(f.client, vault, agentWallet.account.address, { adapters: [], tokens: [ETH, external.weth] });
  assert.equal(p.caps[0]!.left, parseEther("0.008"));
  assert.equal(p.caps[1]!.left, parseEther("0.009"));
});

test("errors come back by name: over the cap, and a stranger", async () => {
  const tooMuch = [actions.weth({ wrap: true, amount: parseEther("0.009") })];
  await assert.rejects(simulateActions(f.client, f.accounts[2]!.address, vault, tooMuch), (e) => mortiseErrorName(e) === "CapExceeded");
  await assert.rejects(
    simulateActions(f.client, f.accounts[5]!.address, vault, [actions.weth({ wrap: true, amount: 1n })]),
    (e) => mortiseErrorName(e) === "NotAgent",
  );
});

test("a send stopped by shouldSend never goes out, before or after signing", async () => {
  const agentWallet = f.wallets[2]!;
  const nonce = await f.client.getTransactionCount({ address: agentWallet.account.address });
  const wrap = [actions.weth({ wrap: true, amount: 1n })];
  await assert.rejects(sendActions(f.client, agentWallet, vault, wrap, { shouldSend: () => false }), /stopped/);
  // True before signing, false right after: the hash never reaches onSigned and nothing is broadcast.
  let asked = 0;
  let signed: string | undefined;
  await assert.rejects(sendActions(f.client, agentWallet, vault, wrap, { shouldSend: () => asked++ === 0, onSigned: (h) => (signed = h) }), /stopped/);
  assert.equal(asked, 2);
  assert.equal(signed, undefined);
  assert.equal(await f.client.getTransactionCount({ address: agentWallet.account.address }), nonce);
  // And with no stop, onSigned gets the hash of the transaction that lands.
  const hash = await sendActions(f.client, agentWallet, vault, wrap, { onSigned: (h) => (signed = h) });
  assert.equal(signed, hash);
  assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");
});

test("a failing call inside a root batch is named, not hidden behind ExecutionFailed", async () => {
  const call: RootCall = { kind: "execute", calls: [gate.setPauser(f.accounts[3]!.address), funds.sendToken(USDG, f.accounts[1]!.address, 10n ** 30n)] };
  await assert.rejects(simulateRootCall(f.client, vault, encodeRootCall(call)), (e) => e instanceof RootCallError && e.source === "call" && e.callIndex === 1);
});

test("a 2-of-3 root needs two keys", async () => {
  const keys = [f.accounts[3]!, f.accounts[4]!, f.accounts[5]!];
  const r: Root = { members: keys.map((k) => ({ type: "ecdsa", signer: k.address })), threshold: 2 };
  const v = await createVault(f.client, f.wallets[0]!, r, 7n);
  await f.wallets[0]!.sendTransaction({ to: v, value: parseEther("0.01") });
  const call: RootCall = { kind: "execute", calls: [gate.setPauser(keys[0]!.address)] };
  await assert.rejects(rootOp(v, call, r, [ecdsaRootSigner(0, keys[0]!)]), /needs 2 signatures/);
  // A wrong key in slot 1 fails validation inside the EntryPoint.
  await assert.rejects(rootOp(v, call, r, [ecdsaRootSigner(0, keys[0]!), ecdsaRootSigner(1, f.accounts[6]!)]), (e) => /AA24|FailedOp/.test(String(e)) || mortiseErrorName(e) === "FailedOp");
  const ok = await rootOp(v, call, r, [ecdsaRootSigner(0, keys[0]!), ecdsaRootSigner(2, keys[2]!)]);
  assert.equal(ok.success, true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "pauser", args: [v] }), keys[0]!.address);
});

test("a passkey root signs with a WebAuthn assertion", async () => {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" });
  const x = toHex(Buffer.from(jwk.x!, "base64url"));
  const y = toHex(Buffer.from(jwk.y!, "base64url"));
  const r: Root = { members: [{ type: "passkey", x, y }], threshold: 1 };
  const passkey: RootKeySigner = {
    index: 0,
    async sign(hash: Hex) {
      const challenge = Buffer.from(hash.slice(2), "hex").toString("base64url");
      const clientDataJSON = JSON.stringify({ type: "webauthn.get", challenge, origin: "https://mortiseagentvault.xyz", crossOrigin: false });
      // rpIdHash, then flags UP and UV, then a zero counter.
      const authenticatorData = Buffer.concat([createHash("sha256").update("mortiseagentvault.xyz").digest(), Buffer.from([0x05, 0, 0, 0, 0])]);
      const message = Buffer.concat([authenticatorData, createHash("sha256").update(clientDataJSON).digest()]);
      const der = sign("sha256", message, { key: privateKey, dsaEncoding: "ieee-p1363" });
      return encodePasskeySignature({
        authenticatorData: toHex(authenticatorData),
        clientDataJSON,
        r: BigInt(toHex(der.subarray(0, 32))),
        s: BigInt(toHex(der.subarray(32))),
      });
    },
  };
  const v = await predictVault(f.client, r, 3n);
  await f.wallets[0]!.sendTransaction({ to: v, value: parseEther("0.05") });
  const res = await rootOp(v, { kind: "execute", calls: [gate.setPauser(f.accounts[6]!.address)] }, r, [passkey], { create: { salt: 3n } });
  assert.equal(res.success, true);
});

test("sub-vault: create, link, run and sweep", async () => {
  assert.equal((await rootOp(vault, subVaults.install(), ownerRoot, [ownerSigner])).success, true);
  const child = await f.client.readContract({ address: mortise.subVaults, abi: subVaultsAbi, functionName: "predictSubVault", args: [vault, 1n] });
  const res = await rootOp(vault, { kind: "execute", calls: [subVaults.create(vault, 1n), gate.acceptChild(child)] }, ownerRoot, [ownerSigner]);
  assert.equal(res.success, true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "liveParent", args: [child] }), vault);
  const keeper = f.accounts[3]!.address;
  assert.equal((await rootOp(vault, { kind: "execute", calls: [subVaults.exec(child, [gate.setPauser(keeper)])] }, ownerRoot, [ownerSigner])).success, true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "pauser", args: [child] }), keeper);

  await f.wallets[0]!.sendTransaction({ to: child, value: parseEther("0.003") });
  const before = await f.client.getBalance({ address: vault });
  assert.equal((await rootOp(vault, { kind: "execute", calls: [subVaults.sweep(child, [ETH])] }, ownerRoot, [ownerSigner])).success, true);
  // The vault paid the userOp's gas, so compare with the swept amount less a small margin.
  assert.ok((await f.client.getBalance({ address: vault })) > before + parseEther("0.0029"));
  assert.equal(await f.client.getBalance({ address: child }), 0n);

  const family = actions.familyTransfer({ token: ETH, to: child, amount: 1n });
  assert.equal((await planAction(f.client, vault, family)).market, markets.familyTransfer(ETH));
});

test("DCA module: the keeper triggers the planned action, early triggers are refused", async () => {
  const keeper = f.wallets[3]!;
  const state = await moduleState.dca(f.client, {
    action: actions.weth({ wrap: true, amount: parseEther("0.0001") }),
    keeper: keeper.account.address,
    interval: 3600n,
    firstAt: await now(),
    runs: 3,
  });
  const res = await rootOp(
    vault,
    {
      kind: "execute",
      calls: [gate.setModule(mortise.dca, true, state), gate.setAdapterAccess(mortise.dca, mortise.weth, true), gate.setCap(mortise.dca, ETH, parseEther("0.001"), DAY)],
    },
    ownerRoot,
    [ownerSigner],
  );
  assert.equal(res.success, true);
  const wethBefore = await balanceOf(external.weth, vault);
  await triggerModule(f.client, keeper, vault, mortise.dca);
  assert.equal((await balanceOf(external.weth, vault)) - wethBefore, parseEther("0.0001"));
  await assert.rejects(triggerModule(f.client, keeper, vault, mortise.dca), (e) => mortiseErrorName(e) === "NotDue");
});

test("deposit router: fee and the counted value", async () => {
  const q = await depositQuote(f.client, vault, ETH, parseEther("0.01"));
  assert.equal(q.fee, parseEther("0.00001"));
  assert.ok(q.usdValue > 0n && q.fitsCap);
  const before = await f.client.getBalance({ address: vault });
  await deposit(f.client, f.wallets[0]!, vault, ETH, parseEther("0.01"));
  assert.equal((await f.client.getBalance({ address: vault })) - before, q.net);
});

test("market helpers match the adapters", async () => {
  const v4Key = { currency0: ETH, currency1: USDG, fee: 500, tickSpacing: 10, hooks: ETH };
  const v4 = await planAction(f.client, vault, actions.uniswapV4Swap({ key: v4Key, zeroForOne: true, amountIn: 1000n, amountOutMinimum: 0n }));
  assert.equal(v4.market, poolId(v4Key));
  const morpho = { loanToken: USDG, collateralToken: USDE, oracle: "0xE64849bd4AD03DfaBbe02bb521de19997a19055f" as Address, irm: "0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1" as Address, lltv: 915_000_000_000_000_000n };
  const m = await planAction(f.client, vault, actions.morpho({ op: "supply", market: morpho, assets: 1000n, shares: 0n }));
  assert.equal(m.market, morphoMarketId(morpho));
  const flap = await planAction(f.client, vault, actions.flap({ tokenIn: ETH, tokenOut: USDG, amountIn: 1000n, minOut: 1n }));
  assert.equal(flap.market, markets.flapPair(ETH, USDG));
  assert.equal(
    await f.client.readContract({ address: mortise.transfer, abi: transferAbi, functionName: "marketOf", args: [USDG, f.accounts[1]!.address] }),
    markets.transfer(USDG, f.accounts[1]!.address),
  );
  const route = { destinationChainId: 1n, recipient: keccak256("0x01"), inputToken: USDG, outputToken: keccak256("0x02"), minRate: 10n ** 36n };
  assert.equal(
    await f.client.readContract({ address: mortise.across, abi: acrossAbi, functionName: "routeOf", args: [route.destinationChainId, route.recipient, route.inputToken, route.outputToken, route.minRate] }),
    markets.acrossRoute(route),
  );
  assert.equal(markets.erc4626(USDG), encodeAbiParameters([{ type: "address" }], [USDG]));
});

test("refuses to remove the root validator", () => {
  assert.throws(() => encodeRootCall({ kind: "uninstallModule", moduleType: 1n, module: mortise.rootValidator, deInitData: "0x" }), /root validator/);
  assert.equal(NEVER, 2n ** 64n - 1n);
});

// Last: it moves the clock a day, which leaves the price feeds stale for anything after it.
test("timelock: paymaster-only, widening waits for a schedule, withdrawals to a destination run at once", async () => {
  const owner = f.accounts[6]!;
  const r = singleKeyRoot(owner.address);
  const s = ecdsaRootSigner(0, owner);
  const v = await createVault(f.client, f.wallets[0]!, r, 9n);
  await f.wallets[0]!.sendTransaction({ to: v, value: parseEther("0.05") });

  // A test sponsor that pays gas for this vault only, funded at the EntryPoint.
  const artifact = JSON.parse(readFileSync(new URL("../../out/SponsorPaymaster.sol/SponsorPaymaster.json", import.meta.url), "utf8"));
  const deployHash = await f.wallets[0]!.deployContract({ abi: artifact.abi, bytecode: artifact.bytecode.object, args: [v] });
  const paymasterAddress = (await f.client.waitForTransactionReceipt({ hash: deployHash })).contractAddress!;
  await f.wallets[0]!.writeContract({
    address: external.entryPoint,
    abi: [{ type: "function", name: "depositTo", inputs: [{ type: "address" }], outputs: [], stateMutability: "payable" }],
    functionName: "depositTo",
    args: [paymasterAddress],
    value: parseEther("0.05"),
  });
  const paymaster = async () => ({ paymaster: paymasterAddress, paymasterVerificationGasLimit: 100_000n, paymasterPostOpGasLimit: 0n, paymasterData: "0x" as Hex });

  assert.equal((await rootOp(v, { kind: "execute", calls: [rootCalls.setPaymasterOnly(true)] }, r, [s])).success, true);
  // From now on a userOp without a paymaster fails validation.
  await assert.rejects(rootOp(v, { kind: "execute", calls: [gate.setPauser(owner.address)] }, r, [s]), /AA24|FailedOp/);
  assert.equal((await rootOp(v, timelock.install(86_400, [owner.address]), r, [s], { paymaster })).success, true);

  const until = (await now()) + 30n * DAY;
  const widen: RootCall = { kind: "execute", calls: [gate.setAgent(f.accounts[2]!.address, until)] };
  await assert.rejects(simulateRootCall(f.client, v, encodeRootCall(widen)), (e) => e instanceof RootCallError && e.source === "hook" && mortiseErrorName(e) === "NotScheduled");
  assert.equal((await rootOp(v, { kind: "execute", calls: [timelock.schedule(widen)] }, r, [s], { paymaster })).success, true);
  const readyAt = await f.client.readContract({ address: mortise.timelock, abi: timelockAbi, functionName: "readyAtOf", args: [v, opId(widen)] });
  assert.ok(readyAt > 0n);
  await assert.rejects(simulateRootCall(f.client, v, encodeRootCall(widen)), (e) => mortiseErrorName(e) === "NotReady");
  await f.test.increaseTime({ seconds: 86_401 });
  await f.test.mine({ blocks: 1 });
  assert.equal((await rootOp(v, widen, r, [s], { paymaster })).success, true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [v, f.accounts[2]!.address] }), until);

  const before = await f.client.getBalance({ address: owner.address });
  assert.equal((await rootOp(v, { kind: "execute", calls: [funds.sendEth(owner.address, parseEther("0.001"))] }, r, [s], { paymaster })).success, true);
  assert.equal((await f.client.getBalance({ address: owner.address })) - before, parseEther("0.001"));
});
