// Further flows against the live Mortise contracts on a mainnet fork: recovery, root rotation, mixed roots,
// install failures, the deposit quote, every remaining adapter encoder and the module encoders.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { createWalletClient, encodeFunctionData, http, parseEther, parseEventLogs, zeroAddress, type Address, type Hex } from "viem";
import {
  ETH,
  actions,
  approveRecovery,
  buildRootOp,
  createVault,
  decodeMortiseError,
  deposit,
  dummyRootSignature,
  packUserOp,
  safe7579Abi,
  userOpHash,
  depositQuote,
  ecdsaRootSigner,
  encodeRootCall,
  erc20Abi,
  executeRecovery,
  external,
  gate,
  markets,
  moduleState,
  mortise,
  mortiseErrorName,
  planAction,
  poolId,
  rateOf,
  revertData,
  robinhood,
  root as rootCalls,
  rootHash,
  rootValidatorAbi,
  routerAbi,
  RootCallError,
  sendUserOpDirect,
  simulateRootCall,
  singleKeyRoot,
  timelock,
  triggerModule,
  vaultStatus,
  type Root,
  type RootCall,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";
import { softPasskey } from "./helpers.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const WETH_USDG_V3: Address = "0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca";
const STEAKHOUSE_USDG: Address = "0xBeEff033F34C046626B8D0A041844C5d1A5409dd";
const VELTRUE: Address = "0xfFAE7282950724aC5E7042be362d590be38B986f";
const VELTRUE_CURVE: Address = "0xCFCB5Dd9E27bF0172fc1CDf39864b051f2B2d596";
const ETH_USD_FEED: Address = "0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9";
const USDG_USD_FEED: Address = "0x61B7e5650328764B076A108EFF5fa7282a1B9aD2";
const DAY = 86_400n;

let f: Awaited<ReturnType<typeof startFork>>;
let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;

const now = async () => (await f.client.getBlock()).timestamp;
const send = async (v: Address, call: RootCall, r: Root, signers: RootKeySigner[]) =>
  sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, v, call, { root: r, signers }));

before(async () => {
  f = await startFork();
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 21n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.2") });
});
after(() => f?.stop());

test("a module that refuses to install is named, behind Safe7579's ExecutionFailed", async () => {
  // The timelock needs paymaster-only mode first.
  const install = timelock.install(86_400, [f.accounts[1]!.address]);
  await assert.rejects(
    simulateRootCall(f.client, vault, encodeRootCall(install)),
    (e) => e instanceof RootCallError && e.source === "install" && mortiseErrorName(e) === "PaymasterRequired",
  );
});

test("a mixed root: a passkey (high s, non-ASCII origin) and an ECDSA key sign together", async () => {
  const pk = softPasskey(0, { highS: true, origin: "https://mörtise.example" });
  const r: Root = { members: [pk.member, { type: "ecdsa", signer: f.accounts[2]!.address }], threshold: 2 };
  const v = await createVault(f.client, f.wallets[0]!, r, 22n);
  await f.wallets[0]!.sendTransaction({ to: v, value: parseEther("0.01") });
  const res = await send(v, { kind: "execute", calls: [gate.setPauser(f.accounts[3]!.address)] }, r, [pk.signer, ecdsaRootSigner(1, f.accounts[2]!)]);
  assert.equal(res.success, true);
});

test("the deposit quote counts what the router counts, with and without a cap", async () => {
  const amount = parseEther("0.01");
  const q = await depositQuote(f.client, vault, ETH, amount);
  assert.equal(q.net, amount - q.fee);
  const hash = await deposit(f.client, f.wallets[0]!, vault, ETH, amount);
  const [ev] = parseEventLogs({ abi: routerAbi, eventName: "Deposited", logs: (await f.client.getTransactionReceipt({ hash })).logs });
  assert.equal(ev?.args.usd, q.usdValue);
  assert.ok(q.usdValue > 0n);

  // With the cap off the router counts nothing, so no price is read. The owner is read from the chain: it moved
  // to the admin vault on 5 Dec 2026.
  const routerOwner = await f.client.readContract({ address: mortise.router, abi: routerAbi, functionName: "owner" });
  await f.test.impersonateAccount({ address: routerOwner });
  await f.test.setBalance({ address: routerOwner, value: parseEther("1") });
  const owner = createWalletClient({ account: routerOwner, chain: robinhood, transport: http(f.url) });
  await f.client.waitForTransactionReceipt({ hash: await owner.writeContract({ address: mortise.router, abi: routerAbi, functionName: "setCap", args: [0n] }) });
  const q0 = await depositQuote(f.client, vault, ETH, amount);
  assert.equal(q0.usdValue, 0n);
  assert.equal(q0.fitsCap, true);
  const before = await f.client.readContract({ address: mortise.router, abi: routerAbi, functionName: "depositedUsd", args: [vault] });
  await deposit(f.client, f.wallets[0]!, vault, ETH, amount);
  assert.equal(await f.client.readContract({ address: mortise.router, abi: routerAbi, functionName: "depositedUsd", args: [vault] }), before);
});

test("every remaining adapter encoder matches the adapter's plan", async () => {
  // Both adapters plan only for a listed market, so listing the SDK's market ids proves them.
  const list: RootCall = {
    kind: "execute",
    calls: [gate.setMarket(mortise.erc4626, markets.erc4626(STEAKHOUSE_USDG), true), gate.setMarket(mortise.pons, markets.ponsCurve(VELTRUE_CURVE), true)],
  };
  assert.equal((await send(vault, list, ownerRoot, [ownerSigner])).success, true);
  const erc = await planAction(f.client, vault, actions.erc4626({ op: "deposit", target: STEAKHOUSE_USDG, amount: 1_000_000n }));
  assert.equal(erc.market, markets.erc4626(STEAKHOUSE_USDG));
  const pons = await planAction(f.client, vault, actions.pons({ side: "buy", token: VELTRUE, amountIn: 10n ** 15n, minOut: 1n }));
  assert.equal(pons.market, markets.ponsCurve(VELTRUE_CURVE));

  const route = { destinationChainId: 1n, recipient: `0x${"11".repeat(32)}` as const, inputToken: USDG, outputToken: `0x${"22".repeat(32)}` as const, minRate: 99n * 10n ** 34n };
  const bridge = actions.across({ ...route, inputAmount: 1_000_000n, outputAmount: 990_000n, quoteTimestamp: Number(await now()), fillDeadline: Number(await now()) + 3600 });
  await assert.rejects(planAction(f.client, vault, bridge), (e) => {
    const d = decodeMortiseError(revertData(e)!);
    return d?.name === "NotListed" && d.args[0] === markets.acrossRoute(route);
  });
  assert.equal((await send(vault, { kind: "execute", calls: [gate.setMarket(mortise.across, markets.acrossRoute(route), true)] }, ownerRoot, [ownerSigner])).success, true);
  assert.equal((await planAction(f.client, vault, bridge)).market, markets.acrossRoute(route));

  // Liquidity needs the vault's price band in both directions of the pair.
  const band: RootCall = {
    kind: "execute",
    calls: [
      gate.setMinRate(external.weth, USDG, rateOf(10n ** 18n, 10n ** 6n)),
      gate.setMinRate(USDG, external.weth, 1n),
      gate.setMinRate(ETH, USDG, rateOf(10n ** 18n, 10n ** 6n)),
      gate.setMinRate(USDG, ETH, 1n),
    ],
  };
  assert.equal((await send(vault, band, ownerRoot, [ownerSigner])).success, true);
  const v3 = await planAction(
    f.client,
    vault,
    actions.uniswapV3Liquidity({ op: "mint", token0: external.weth, token1: USDG, fee: 100, tickLower: -887272, tickUpper: 887272, amount0: 10n ** 15n, amount1: 10n ** 6n, amount0Min: 0n, amount1Min: 0n }),
  );
  assert.equal(v3.market, markets.uniswapV3Pool(WETH_USDG_V3));
  const key = { currency0: ETH, currency1: USDG, fee: 500, tickSpacing: 10, hooks: zeroAddress };
  const v4 = await planAction(f.client, vault, actions.uniswapV4Liquidity({ op: "mint", key, tickLower: -887270, tickUpper: 887270, liquidity: 10n ** 9n, amount0: 10n ** 15n, amount1: 10n ** 7n }));
  assert.equal(v4.market, poolId(key));
});

test("automation and rebalance states come from the modules' encoders and install", async () => {
  const keeper = f.wallets[3]!;
  const tasks = await moduleState.automation(f.client, [
    {
      keeper: keeper.account.address,
      nextAt: await now(),
      interval: 3600n,
      runsLeft: 2,
      group: 0,
      condition: { feed: { feed: zeroAddress, maxAge: 0, stockToken: zeroAddress }, above: false, price: 0n },
      steps: [{ action: actions.weth({ wrap: true, amount: 10n ** 14n }), token: ETH, keep: 0n, bps: 0, word: 0, amount: 10n ** 14n }],
    },
  ]);
  const pairs = await moduleState.rebalance(f.client, [
    {
      keeper: keeper.account.address,
      tokenA: ETH,
      tokenB: USDG,
      feedA: { feed: ETH_USD_FEED, maxAge: 86_400, stockToken: zeroAddress },
      feedB: { feed: USDG_USD_FEED, maxAge: 86_400, stockToken: zeroAddress },
      targetBpsA: 5000,
      bandBps: 500,
      slippageBps: 100,
      interval: 3600n,
      nextAt: await now(),
      minTradeUsd: 10n * 10n ** 18n,
      sellA: actions.uniswapV3Swap({ tokenIn: ETH, tokenOut: USDG, fee: 100, amountIn: 0n, amountOutMinimum: 0n }),
      wordA: 3,
      minOutWordA: 4,
      sellB: actions.uniswapV3Swap({ tokenIn: USDG, tokenOut: ETH, fee: 100, amountIn: 0n, amountOutMinimum: 0n }),
      wordB: 3,
      minOutWordB: 4,
    },
  ]);
  const res = await send(
    vault,
    {
      kind: "execute",
      calls: [
        gate.setModule(mortise.automation, true, tasks),
        gate.setAdapterAccess(mortise.automation, mortise.weth, true),
        gate.setMarket(mortise.weth, markets.weth(), true),
        gate.setCap(mortise.automation, ETH, parseEther("0.001"), DAY),
        gate.setModule(mortise.rebalance, true, pairs),
      ],
    },
    ownerRoot,
    [ownerSigner],
  );
  assert.equal(res.success, true);
  const before = await f.client.readContract({ address: external.weth, abi: erc20Abi, functionName: "balanceOf", args: [vault] });
  await triggerModule(f.client, keeper, vault, mortise.automation);
  assert.equal((await f.client.readContract({ address: external.weth, abi: erc20Abi, functionName: "balanceOf", args: [vault] })) - before, 10n ** 14n);
});

test("setRootKey rotates the root at once", async () => {
  const next = singleKeyRoot(f.accounts[5]!.address);
  assert.equal((await send(vault, { kind: "execute", calls: [rootCalls.setRootKey(next)] }, ownerRoot, [ownerSigner])).success, true);
  const call: RootCall = { kind: "execute", calls: [gate.setPauser(f.accounts[2]!.address)] };
  await assert.rejects(send(vault, call, ownerRoot, [ownerSigner]), /AA24|FailedOp/);
  assert.equal((await send(vault, call, next, [ecdsaRootSigner(0, f.accounts[5]!)])).success, true);
});

test("the gas-estimation dummy follows the members that actually sign", async () => {
  const pk = softPasskey(1);
  const r: Root = { members: [{ type: "ecdsa", signer: f.accounts[2]!.address }, pk.member], threshold: 1 };
  const v = await createVault(f.client, f.wallets[0]!, r, 24n);
  await f.wallets[0]!.sendTransaction({ to: v, value: parseEther("0.01") });
  const op = await buildRootOp(f.client, v, { kind: "execute", calls: [gate.setPauser(f.accounts[3]!.address)] }, { root: r, signers: [pk.signer] });
  const hash = await userOpHash(f.client, op);
  const gasOf = (signature: Hex) =>
    f.client.estimateGas({ account: external.entryPoint, to: v, data: encodeFunctionData({ abi: safe7579Abi, functionName: "validateUserOp", args: [packUserOp({ ...op, signature }), hash, 0n] }) });
  const [real, dummyForSigner, dummyDefault] = await Promise.all([gasOf(op.signature), gasOf(dummyRootSignature(r, [1])), gasOf(dummyRootSignature(r))]);
  // The default dummy takes the cheaper ECDSA path; the signer's dummy takes the passkey path, within the allowance.
  assert.ok(dummyForSigner > dummyDefault + 5_000n, `${dummyForSigner} vs ${dummyDefault}`);
  assert.ok(real >= dummyForSigner && real - dummyForSigner < 20_000n, `real ${real}, dummy ${dummyForSigner}`);
  assert.equal((await send(v, { kind: "execute", calls: [gate.setPauser(f.accounts[3]!.address)] }, r, [pk.signer])).success, true);
});

// Last: it moves the clock 7 days, which leaves the price feeds stale for anything after it.
test("guardians replace the root after the delay; the old key stops working", async () => {
  const old = f.accounts[4]!;
  const r = singleKeyRoot(old.address);
  const v = await createVault(f.client, f.wallets[0]!, r, 23n);
  await f.wallets[0]!.sendTransaction({ to: v, value: parseEther("0.02") });
  const guardians = [f.accounts[5]!.address, f.accounts[6]!.address];
  assert.equal((await send(v, { kind: "execute", calls: [rootCalls.setGuardians(guardians, 2n, 7n * DAY)] }, r, [ecdsaRootSigner(0, old)])).success, true);
  const s = await vaultStatus(f.client, v);
  assert.ok(s.exists);
  if (!s.exists) return;
  assert.deepEqual(s.recovery, { guardians, threshold: 2n, delay: 7n * DAY });

  const next = singleKeyRoot(f.accounts[3]!.address);
  await approveRecovery(f.client, f.wallets[5]!, v, next);
  const hash = await approveRecovery(f.client, f.wallets[6]!, v, next);
  const [ready] = parseEventLogs({ abi: rootValidatorAbi, eventName: "RecoveryReady", logs: (await f.client.getTransactionReceipt({ hash })).logs });
  assert.equal(ready?.args.rootHash, rootHash(next));
  await assert.rejects(executeRecovery(f.client, f.wallets[0]!, v, next), (e) => mortiseErrorName(e) === "RecoveryNotReady");
  await f.test.increaseTime({ seconds: Number(7n * DAY) + 1 });
  await f.test.mine({ blocks: 1 });
  await executeRecovery(f.client, f.wallets[0]!, v, next);

  const call: RootCall = { kind: "execute", calls: [gate.setPauser(f.accounts[2]!.address)] };
  await assert.rejects(send(v, call, r, [ecdsaRootSigner(0, old)]), /AA24|FailedOp/);
  assert.equal((await send(v, call, next, [ecdsaRootSigner(0, f.accounts[3]!)])).success, true);
});
