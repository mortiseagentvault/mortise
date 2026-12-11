// The contracts added after the first deployment, against the live ones on a mainnet fork: every new action
// encoder and market id, the compound state, the pause guard and an x402 payment through the escrow.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { after, before, test } from "node:test";
import { encodePaymentRequiredHeader, decodePaymentSignatureHeader, encodePaymentResponseHeader } from "@x402/core/http";
import { ExactEvmScheme } from "@x402/evm/exact/facilitator";
import { toFacilitatorEvmSigner } from "@x402/evm";
import { publicActions } from "viem";
import { encodeFunctionData, keccak256, maxUint256, pad, parseEther, toHex, zeroAddress, type Address, type Hex } from "viem";
import {
  ETH,
  X402_SIGNATURE,
  actions,
  buildRootOp,
  ccipAbi,
  compoundWords,
  createVault,
  ecdsaRootSigner,
  erc8004Abi,
  external,
  gate,
  gateAbi,
  layerZeroOftAbi,
  lighterAbi,
  markets,
  moduleState,
  payX402,
  morphoBorrowAbi,
  mortise,
  pauseGuard,
  planAction,
  priorsAbi,
  rateOf,
  sendUserOpDirect,
  singleKeyRoot,
  x402Escrow,
  x402EscrowAbi,
  x402Payment,
  type Root,
  type RootCall,
  type RootKeySigner,
} from "@mortiseagentvault/sdk";
import { startFork } from "./fork.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const USDE: Address = "0x5d3a1Ff2b6BAb83b63cd9AD0787074081a52ef34";
const CBBTC: Address = "0xCEC185eB182c47d1bA1EFc84e6959e18cd620Be4";
const V2_WETH_USDG: Address = "0x8803c117ccae7B5146297876c2A25DF135141C4d";
const PCS_V3_WETH_USDG: Address = "0x88A8E96E7785d378825e8B5D7FC0e6f62487061E";
const PCS_CL_POOL_MANAGER: Address = "0xeE04c68742e6Bf434bE8039580D2e89BBE55bc6f";
const AERO_WETH_USDG: Address = "0x7615926023bb149f36095645C2a81DC367d39750";
const BEEFY_VAULT: Address = "0x965f69d0a64d436defEB4e0d2f49521D89c11894";
const PENDLE_MARKET: Address = "0xC2B89e6EcA583e2c232201ac557E9bE58AF55f4c";
const NATIVE: Address = "0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE";
const BASE_SELECTOR = 15971525489660198786n;
const ETHEREUM_EID = 30101;
const DAY = 86_400n;

const lista = { loanToken: USDG, collateralToken: external.weth, oracle: "0x5Cd69B255b262630C016C8374CdDF2fd242fcD3a" as Address, irm: "0xA2525f5d495aDfc370F5674CD39365d0233d95Fc" as Address, lltv: 86n * 10n ** 16n };
const morpho = { loanToken: USDG, collateralToken: USDE, oracle: "0xE64849bd4AD03DfaBbe02bb521de19997a19055f" as Address, irm: "0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1" as Address, lltv: 915_000_000_000_000_000n };
const infinityKey = { currency0: external.weth, currency1: USDG, hooks: zeroAddress, poolManager: PCS_CL_POOL_MANAGER, fee: 90, parameters: pad(toHex(0x10000), { size: 32 }) };

// Floors of 1000 USDG per ETH and 1/5000 ETH per USDG, in the Gate's per-1e36 unit.
const ETH_USDG_RATE = rateOf(10n ** 18n, 1000n * 10n ** 6n);
const USDG_ETH_RATE = rateOf(10n ** 6n, 10n ** 18n / 5000n);
const floorOf = (amountIn: bigint, rate: bigint) => (amountIn * rate + 10n ** 36n - 1n) / 10n ** 36n;

let f: Awaited<ReturnType<typeof startFork>>;
let vault: Address;
let ownerRoot: Root;
let ownerSigner: RootKeySigner;

const now = async () => (await f.client.getBlock()).timestamp;
const send = async (call: RootCall) => sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, vault, call, { root: ownerRoot, signers: [ownerSigner] }));

before(async () => {
  f = await startFork();
  ownerRoot = singleKeyRoot(f.accounts[1]!.address);
  ownerSigner = ecdsaRootSigner(0, f.accounts[1]!);
  vault = await createVault(f.client, f.wallets[0]!, ownerRoot, 31n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("0.2") });
});
after(() => f?.stop());

test("market helpers of the added adapters match their contracts", async () => {
  const read = (address: Address, abi: readonly unknown[], functionName: string, args: readonly unknown[] = []) =>
    f.client.readContract({ address, abi: abi as never, functionName: functionName as never, args: args as never });
  const lz = { dstEid: ETHEREUM_EID, to: pad(f.accounts[3]!.address), minRate: 99n * 10n ** 34n, maxFee: parseEther("0.003") };
  assert.equal(await read(mortise.layerZeroOft, layerZeroOftAbi, "routeOf", [lz.dstEid, lz.to, lz.minRate, lz.maxFee]), markets.layerZeroRoute(lz));
  const cc = { destinationChainSelector: BASE_SELECTOR, receiver: f.accounts[3]!.address, token: CBBTC, maxFee: parseEther("0.0005") };
  assert.equal(await read(mortise.ccip, ccipAbi, "routeOf", [cc.destinationChainSelector, cc.receiver, cc.token, cc.maxFee]), markets.ccipRoute(cc));
  assert.equal(await read(mortise.morphoBorrow, morphoBorrowAbi, "marketOf", [morpho, 5n * 10n ** 17n]), markets.morphoBorrow(morpho, 5n * 10n ** 17n));
  assert.equal(await read(mortise.priors, priorsAbi, "borrowOf", [8811n]), markets.priorsBorrow(8811n));
  assert.equal(await read(mortise.priors, priorsAbi, "LEND"), markets.priorsLend());
  assert.equal(await read(mortise.lighter, lighterAbi, "MARKET"), markets.lighter());
  assert.equal(await read(mortise.erc8004, erc8004Abi, "IDENTITY"), markets.erc8004());
  assert.equal(markets.x402Payee(USDG), pad(USDG.toLowerCase() as Hex));
});

test("every added adapter encoder matches the adapter's plan", async () => {
  const payee = f.accounts[4]!.address;
  const lz = { dstEid: ETHEREUM_EID, to: pad(f.accounts[3]!.address), minRate: 99n * 10n ** 34n, maxFee: parseEther("0.003") };
  const cc = { destinationChainSelector: BASE_SELECTOR, receiver: f.accounts[3]!.address, token: CBBTC, maxFee: parseEther("0.0005") };
  // Floors for the swaps, both directions of ETH, WETH and USDG for the liquidity band, and the listed markets.
  const setup: RootCall = {
    kind: "execute",
    calls: [
      gate.setMinRate(ETH, USDG, ETH_USDG_RATE),
      gate.setMinRate(USDG, ETH, USDG_ETH_RATE),
      gate.setMinRate(external.weth, USDG, ETH_USDG_RATE),
      gate.setMinRate(USDG, external.weth, USDG_ETH_RATE),
      gate.setMarket(mortise.listaLending, markets.listaLending(lista), true),
      gate.setMarket(mortise.beefy, markets.beefy(BEEFY_VAULT), true),
      gate.setMarket(mortise.pendle, markets.pendle(PENDLE_MARKET), true),
      gate.setMarket(mortise.x402, markets.x402Payee(payee), true),
      gate.setMarket(mortise.layerZeroOft, markets.layerZeroRoute(lz), true),
      gate.setMarket(mortise.ccip, markets.ccipRoute(cc), true),
      gate.setMarket(mortise.morphoBorrow, markets.morphoBorrow(morpho, 5n * 10n ** 17n), true),
    ],
  };
  assert.equal((await send(setup)).success, true);

  const expect = async (action: ReturnType<typeof actions.weth>, market: Hex, what: string) => assert.equal((await planAction(f.client, vault, action)).market, market, what);
  await expect(actions.uniswapV2Swap({ tokenIn: ETH, tokenOut: USDG, amountIn: 10n ** 16n, amountOutMinimum: 0n }), markets.uniswapV2Pair(V2_WETH_USDG), "uniswapV2");
  await expect(actions.pancakeV3Swap({ tokenIn: ETH, tokenOut: USDG, fee: 500, amountIn: 10n ** 16n, amountOutMinimum: 0n }), markets.pancakeV3Pool(PCS_V3_WETH_USDG), "pancakeV3");
  await expect(actions.pancakeInfinitySwap({ key: infinityKey, zeroForOne: true, amountIn: 10n ** 16n, amountOutMinimum: 0n }), markets.pancakeInfinityPool(infinityKey), "pancakeInfinity");
  await expect(actions.aeroSlipstreamSwap({ tokenIn: ETH, tokenOut: USDG, tickSpacing: 50, amountIn: 10n ** 16n, amountOutMinimum: 0n }), markets.aeroPool(AERO_WETH_USDG), "aeroSlipstream");

  // OneInchAdapterV2 takes the router's swap only: the router pays the vault from its own balance.
  const swapCall = encodeFunctionData({
    abi: [
      {
        type: "function",
        name: "swap",
        inputs: [
          { name: "executor", type: "address" },
          {
            name: "desc",
            type: "tuple",
            components: [
              { name: "srcToken", type: "address" },
              { name: "dstToken", type: "address" },
              { name: "srcReceiver", type: "address" },
              { name: "dstReceiver", type: "address" },
              { name: "amount", type: "uint256" },
              { name: "minReturnAmount", type: "uint256" },
              { name: "flags", type: "uint256" },
            ],
          },
          { name: "data", type: "bytes" },
        ],
        outputs: [{ type: "uint256" }, { type: "uint256" }],
        stateMutability: "payable",
      },
    ],
    functionName: "swap",
    args: [f.accounts[5]!.address, { srcToken: NATIVE, dstToken: USDG, srcReceiver: f.accounts[5]!.address, dstReceiver: vault, amount: 10n ** 16n, minReturnAmount: floorOf(10n ** 16n, ETH_USDG_RATE), flags: 0n }, "0x"],
  });
  await expect(actions.oneInch({ tokenOut: USDG, ethIn: 10n ** 16n, routerCalldata: swapCall }), markets.swapPair(ETH, USDG), "oneInch");
  assert.equal(actions.oneInch({ tokenOut: USDG, ethIn: 10n ** 16n, routerCalldata: swapCall }).adapter, mortise.oneInchV2);
  const ethUnoswap = encodeFunctionData({
    abi: [{ type: "function", name: "ethUnoswap", inputs: [{ name: "minReturn", type: "uint256" }, { name: "dex", type: "uint256" }], outputs: [{ type: "uint256" }], stateMutability: "payable" }],
    functionName: "ethUnoswap",
    args: [floorOf(10n ** 16n, ETH_USDG_RATE), BigInt(V2_WETH_USDG) | (1n << 247n)],
  });
  assert.throws(() => actions.oneInch({ tokenOut: USDG, ethIn: 10n ** 16n, routerCalldata: ethUnoswap }), /must be swap/);
  assert.throws(() => actions.sushi({ snwapCalldata: "0x" }), /no longer offered/);

  await expect(actions.listaLending({ op: "supply", market: lista, assets: 10n ** 6n, shares: 0n }), markets.listaLending(lista), "listaLending");
  await expect(actions.aaveV3({ op: "supply", asset: USDG, amount: 10n ** 6n }), markets.aaveV3(USDG), "aaveV3");
  await expect(actions.aaveV3({ op: "withdraw", asset: USDG, amount: maxUint256 }), markets.aaveV3(USDG), "aaveV3 withdraw all");
  await expect(actions.priors({ op: "deposit", amount: 10n ** 6n, minShares: 0n }), markets.priorsLend(), "priors deposit");
  await expect(actions.priors({ op: "withdraw", shares: 10n ** 6n }), markets.priorsLend(), "priors withdraw");
  await expect(actions.beefy({ op: "vaultDeposit", target: BEEFY_VAULT, amount: 10n ** 6n }), markets.beefy(BEEFY_VAULT), "beefy");
  await expect(actions.pendle({ op: "buy", market: PENDLE_MARKET, token: USDG, amountIn: 10n ** 6n, minOut: 0n }), markets.pendle(PENDLE_MARKET), "pendle");
  await expect(
    actions.aeroLiquidity({ op: "mint", token0: external.weth, token1: USDG, tickSpacing: 50, tickLower: -887250, tickUpper: 887250, amount0: 10n ** 15n, amount1: 10n ** 6n, amount0Min: 0n, amount1Min: 0n }),
    markets.aeroPool(AERO_WETH_USDG),
    "aeroLiquidity",
  );
  await expect(actions.lighter({ op: "deposit", amount: 10n ** 6n }), markets.lighter(), "lighter deposit");
  await expect(actions.lighter({ op: "withdraw", accountIndex: 57151, amount: 10n ** 6n }), markets.lighter(), "lighter withdraw");
  await expect(actions.lighter({ op: "cancelAll", accountIndex: 57151 }), markets.lighter(), "lighter cancel");
  await expect(actions.layerZeroOft({ ...lz, amountLD: 10n ** 6n, minAmountLD: 99n * 10n ** 4n }), markets.layerZeroRoute(lz), "layerZeroOft");
  await expect(actions.ccip({ ...cc, amount: 1000n }), markets.ccipRoute(cc), "ccip");
  await expect(actions.morphoBorrow({ op: "supplyCollateral", market: morpho, amount: 10n ** 18n, maxLtv: 5n * 10n ** 17n }), markets.morphoBorrow(morpho, 5n * 10n ** 17n), "morphoBorrow");
  await expect(actions.erc8004({ op: "register", uri: "https://example.com/agent.json" }), markets.erc8004(), "erc8004 register");
  await expect(actions.erc8004({ op: "setMetadata", agentId: 1n, key: "role", value: toHex("trader") }), markets.erc8004(), "erc8004 metadata");
  const t = await now();
  await expect(actions.x402({ to: payee, value: 1000n, validAfter: t - 600n, validBefore: t + 300n, nonce: keccak256("0x01") }), markets.x402Payee(payee), "x402");
});

test("the compound state comes from the module's encoder", async () => {
  const increase = actions.uniswapV3Liquidity({ op: "increase", tokenId: 1n, liquidity: 0n, amount0: 0n, amount1: 0n, amount0Min: 0n, amount1Min: 0n });
  const state = await moduleState.compound(f.client, [
    {
      keeper: f.accounts[2]!.address,
      nextAt: await now(),
      interval: DAY,
      collectedAt: 0n,
      collect: actions.uniswapV3Liquidity({ op: "collect", tokenId: 1n }),
      deposit: increase,
      token0: external.weth,
      token1: USDG,
      word0: compoundWords.increase.word0,
      word1: compoundWords.increase.word1,
      min0: 10n ** 12n,
      min1: 100n,
      base0: 0n,
      base1: 0n,
    },
  ]);
  assert.match(state, /^0x[0-9a-f]+$/);
  // The words the module writes are the amounts of the increase template.
  const word = (i: number) => BigInt(`0x${increase.data.slice(2 + 64 * i, 2 + 64 * (i + 1))}`);
  assert.equal(word(compoundWords.increase.word0 - 2), 1n, "the tokenId sits two words before amount0");
  assert.equal(word(compoundWords.increase.word0), 0n);
  assert.equal(word(compoundWords.increase.word1), 0n);
});

test("pause guard: the root names a watcher, the watcher pauses, the root unpauses", async () => {
  const watcher = f.wallets[2]!;
  const setup: RootCall = { kind: "execute", calls: [gate.setPauser(mortise.pauseGuard), pauseGuard.setWatcher(watcher.account.address, true)] };
  assert.equal((await send(setup)).success, true);
  const p = pauseGuard.pause(vault);
  await f.client.waitForTransactionReceipt({ hash: await watcher.sendTransaction({ to: p.to, data: p.data }) });
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isPaused", args: [vault] }), true);
  assert.equal((await send({ kind: "execute", calls: [gate.unpause()] })).success, true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isPaused", args: [vault] }), false);
});

test("x402: the escrow approves the SDK's payment by its digest, and an uncollected one comes back", async () => {
  const [agent, payee] = [f.accounts[2]!, f.accounts[4]!.address];
  const setup: RootCall = {
    kind: "execute",
    calls: [gate.setAgent(agent.address, (await now()) + DAY), gate.setAdapterAccess(agent.address, mortise.x402, true), gate.setCap(agent.address, USDG, 10n ** 6n, DAY)],
  };
  assert.equal((await send(setup)).success, true);
  // USDG for the vault, from the Morpho Blue singleton that holds plenty of it.
  const holder: Address = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010";
  await f.test.impersonateAccount({ address: holder });
  await f.test.setBalance({ address: holder, value: parseEther("1") });
  const usdgTransfer = encodeFunctionData({ abi: [{ type: "function", name: "transfer", inputs: [{ type: "address" }, { type: "uint256" }], outputs: [{ type: "bool" }], stateMutability: "nonpayable" }], functionName: "transfer", args: [vault, 10n ** 6n] });
  await f.client.waitForTransactionReceipt({ hash: await f.test.sendUnsignedTransaction({ from: holder, to: USDG, data: usdgTransfer }) });

  const t = await now();
  const pay = { to: payee, value: 1000n, validAfter: t - 600n, validBefore: t + 300n, nonce: keccak256(toHex("sdk-x402")) };
  const action = actions.x402(pay);
  const hash = await f.wallets[2]!.writeContract({ address: mortise.gate, abi: gateAbi, functionName: "execute", args: [vault, [action]] });
  assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");

  const payload = x402Payment(pay);
  assert.equal(payload.authorization.from, mortise.x402Escrow);
  assert.equal(payload.signature, X402_SIGNATURE);
  assert.equal((X402_SIGNATURE.length - 2) / 2, 65);
  const digest = await f.client.readContract({ address: mortise.x402Escrow, abi: x402EscrowAbi, functionName: "digestFor", args: [pay.to, pay.value, pay.validAfter, pay.validBefore, pay.nonce] });
  assert.equal(await f.client.readContract({ address: mortise.x402Escrow, abi: x402EscrowAbi, functionName: "isValidSignature", args: [digest, X402_SIGNATURE] }), "0x1626ba7e");

  await f.test.increaseTime({ seconds: 400 });
  await f.test.mine({ blocks: 1 });
  const before = await f.client.readContract({ address: USDG, abi: [{ type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" }], functionName: "balanceOf", args: [vault] });
  const r = x402Escrow.reclaim(pay.nonce);
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[3]!.sendTransaction({ to: r.to, data: r.data }) });
  const back = await f.client.readContract({ address: USDG, abi: [{ type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" }], functionName: "balanceOf", args: [vault] });
  assert.equal(back - before, 1000n, "the payment is back in the vault");
});

test("payX402 pays a seller whose facilitator is the official @x402/evm one, and refuses an unlisted payee", async () => {
  const [agent, payee, facilitatorWallet] = [f.wallets[2]!, f.accounts[6]!.address, f.wallets[5]!];
  // viem's simulateCalls is more general than the facilitator's signer type, which only narrows the call shape.
  const signer = { ...facilitatorWallet.extend(publicActions), address: facilitatorWallet.account.address } as unknown as Parameters<typeof toFacilitatorEvmSigner>[0];
  const facilitator = new ExactEvmScheme(toFacilitatorEvmSigner(signer));
  const accepted = { scheme: "exact", network: "eip155:4663", amount: "20000", asset: USDG, payTo: payee, maxTimeoutSeconds: 300, extra: { name: "Global Dollar", version: "1" } } as const;
  const resource = { url: "http://127.0.0.1/", description: "test", mimeType: "application/json" };
  const server = createServer(async (req, res) => {
    const header = req.headers["payment-signature"];
    if (!header) {
      res.writeHead(402, { "PAYMENT-REQUIRED": encodePaymentRequiredHeader({ x402Version: 2, error: "payment required", resource, accepts: [accepted] }) });
      return res.end("{}");
    }
    const payload = decodePaymentSignatureHeader(header as string);
    const verify = await facilitator.verify(payload, accepted);
    const settle = verify.isValid ? await facilitator.settle(payload, accepted) : undefined;
    res.writeHead(settle?.success ? 200 : 402, settle ? { "PAYMENT-RESPONSE": encodePaymentResponseHeader(settle) } : {});
    res.end(JSON.stringify({ verify }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${(server.address() as { port: number }).port}/`;
  try {
    await assert.rejects(payX402(f.client, agent, vault, url, { maxValue: 100_000n }), /is not listed/);
    await assert.rejects(payX402(f.client, agent, vault, url, { maxValue: 10_000n }), /above the 10000/);
    assert.equal((await send({ kind: "execute", calls: [gate.setMarket(mortise.x402, markets.x402Payee(payee), true)] })).success, true);
    const balanceOf = { address: USDG, abi: [{ type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" }], functionName: "balanceOf", args: [payee] } as const;
    const before = await f.client.readContract(balanceOf);
    const paid = await payX402(f.client, agent, vault, url, { maxValue: 100_000n });
    assert.equal(paid.status, 200, paid.body);
    assert.equal(paid.collected, true);
    assert.equal(paid.settlement?.success, true);
    assert.equal((await f.client.readContract(balanceOf)) - before, 20_000n, "the payee received the price");
  } finally {
    server.close();
  }
});

