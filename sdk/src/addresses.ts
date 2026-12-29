import { defineChain, type Address, type Chain } from "viem";

/** Robinhood Chain mainnet. */
export const robinhood: Chain = defineChain({
  id: 4663,
  name: "Robinhood Chain",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc.mainnet.chain.robinhood.com"] } },
  blockExplorers: { default: { name: "Blockscout", url: "https://robinhoodchain.blockscout.com" } },
});

/** Mortise contracts on Robinhood Chain, as in deployments/4663.json. */
export const mortise = {
  rootValidator: "0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC",
  gate: "0x5713DF62cFa2dACe935fc207543817dd6348b567",
  setup: "0x0085085ce5771B03Fb0E9f4DbA802189cb9F9Dc5",
  factory: "0xCbB00808600C62C008C9F6cd3b8A0b0a1374d3A8",
  subVaults: "0x7d42FD334B2e342234eb47c0Caf4b3012260F81b",
  signer: "0x4b26cb1c6f31d1749F741cC7dF5e25B4CbfF827a",
  timelock: "0x45d02022232D78AA78716B837DDD63fb57Af40Be",
  router: "0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d",
  uniswapV3: "0x61DCf90FeE816EbD025766663cDF0598AE916f79",
  uniswapV3Liquidity: "0x6581543E5b0b42E3dD066e1eF6AF4C6a60309aF2",
  uniswapV4: "0x0A2C90C1CF8a827515971d9913E988f716DF73f6",
  uniswapV4Liquidity: "0x0Af90790a50295D396408a71F9cCC7b49bF4ec19",
  ponsTrader: "0x86775d6Ce307aAc55a42eB86612FC2b3aB55677a",
  pons: "0x16Cb81C4C61FA7064D7325B8fA344E45833A391D",
  flap: "0x869bb75F26D03a4B23952f1A29960bE015eE2bDa",
  morphoBlue: "0xA972dF5d1196f5a0247de2d81fDAf801796C1D16",
  erc4626: "0xD4d2827b2a8580bd6DbF2F0Bdcce239F795aAa61",
  transfer: "0x9171159781C91133009EEfEb528397b256aEf347",
  weth: "0xcb7EE95d267676Cc875a64A293A353604d497F30",
  across: "0x3716d6CD2D06CEC9a1e9067eaEdD2D2F7467bD21",
  familyTransfer: "0x398f4003F11197d70744D14423114D81280B5042",
  dca: "0xC319309684725a0cF3F712F630A9e7c63ACE345a",
  automation: "0x2aFf436334EbcafA4233363fcAf95bFE63219d7d",
  rebalance: "0xe6e501a2A6422587E8c81813B805D52B4b4fFc57",
  uniswapV2: "0x41D0Be363De3b05F4A3C94820B690b1851A8a1Ed",
  pancakeV3: "0xe35C76466C723C88E75B12469E813488065b6Eab",
  pancakeInfinity: "0x1e403cf84375845216EB8335C84724033FB4FE44",
  aeroSlipstream: "0x8Ef073497C2782b31Bd691A8230FDcc6E9c1Aa0C",
  oneInch: "0xBBf54683bEa7964D4F54F68e61F50053e4a348FF",
  sushi: "0xF03FDF71b37473865B7aee99ff1349458efE6bD1",
  listaLending: "0x91880854d8738564FcC681E2A14CD9186e7a0508",
  aaveV3: "0x3b1e415443ccBB11c5B0e64a71A33c6F3Ab70989",
  priors: "0xc7FB4a6B54b3ba55E31A7F58bA5d45169B2A6Fe9",
  beefy: "0x61dB2eFA7561A9b99E3226d118b5Db9b7F63b92a",
  pendle: "0xe7B2BbFc3b2d5eE81991043A1FE35B52D86Fa249",
  aeroLiquidity: "0x61DF34fE62a3276D819EA9D599479615b63a1DB0",
  lighter: "0xEE4CBD35bA70cd69d71D3b130f142b1886f7F67a",
  layerZeroOft: "0x61FE2335508cB2Cf818b173d6900bAE8cC720eAf",
  ccip: "0xfA875b19C28d32eeebfc5cE2d33dF1Df634f06e9",
  morphoBorrow: "0xA89b35F26466d28D4270B728DA6B6643888707f0",
  erc8004: "0x40714A05fF27C0fF24106299b1b584BCaedAa76b",
  x402Escrow: "0x0fCB7f2e7023e94eCD7c31D831b3f172931723e1",
  x402: "0xa3e7A52413be4c050f9d613c00b614f5dc59cCEb",
  pauseGuard: "0x0a880ce9c5D521AC35Dd7215238a84EB715e8eb0",
  compound: "0xfd774AdE825d243B08b4e028B59216E39A0Cd4a0",
  quantumLock: "0x5fB0b325d51849ddDA549f4FE893581a30ce1664",
  quantumSetup: "0xfB0135aD755F8b718317a05A31Efc127D07e45F5",
  quantumFactory: "0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A",
  quantumSigner: "0x1ED337bf95b8DFCb6a9aFcC96a576e48A04cb592",
  quantumTimelock: "0x033cb237C9884E61f8629Ec1CB20a53A4Bf51993",
  quantumCheck: "0x92d006B925556335FfF36A5169B254E8E8692941",
  quantumAgents: "0x063fA59C6B6938d6e2Acf07BAED9c5D644A05131",
  gasTanks: "0xDE7e58b3a3e28Cb52b89430a568E4f374DBF273A",
  burner: "0xC952490A4B76575a3450F5462C21dd4bfdbe72EF",
  feeSplitter: "0xFbEF697601ad89DaA81cd228dF7d0fdAf8fb34c1",
  agentLeases: "0x6780e116749Ee4DEafd3B312D69E2aC794a74A98",
  exitTanks: "0x10ae98D27Daa0aF46BE1890C59E6f36b36f41041",
  cosignedAgents: "0x79916c6D06d16f2d23F1cfE8EF5b6FCb03Aad09A",
  restoreCounter: "0xc8C5Eab02c85E532e976dee7908449c224809Ed3",
  slhDsa128s: "0x69f2f5a002ACF42e49c2e3A785576ba1c4A6A4b3",
  lockV2: "0xbE0D875017Ad76f334A1d560dE1497F07D3aB797",
  lockV2Setup: "0x3Cfb6947059780f6775025de6AaF24C871795661",
  lockV2Factory: "0x03bb03E3bdA48f9442370D5C53a3239632Dae862",
  lockV2Signer: "0x649c2D38ED72c5e60aB70252b46f8466DE254E23",
  lockV2Timelock: "0x79082D2ACe03204cb6C5A25e7EBBec116AD2e324",
  lockV2Check: "0x6bB2d82480dE43d9F84BD4a90a9bd7343e6f1Ae0",
  gasTanksV2: "0xbdEDb9e0E4c5ba27aD6C6813d0c88F8F11A5d990",
  exitTanksV2: "0xbb0bDBF6Db97Bb0fC123FFb6687854D5C63D0748",
  bellwetherLadder: "0x3cb48f8712f0b2D3f764D3938Cf0B799207b1574",
  creatorFeeSplitter: "0x51d018309F52f19a026E53B02e69E3f031Eb1635",
  bellwetherGuard: "0x62DE43077C5Fb42a373Fe1a46d725012a914E29A",
  x402Payer: "0x5560b2792462523aa8574E896437Da5EbEd20A1C",
  callAdapters: "0x10cB6863B1D882076eA14D936500e9308074F5f5",
  oneInchV2: "0x5acEF57eE53aeb5Ba8C74CfdC2897Fe5d8dF2096",
  agentLeasesV2: "0xbA4441168557a3feA0897b897A00A8F0333791C8",
  callAdaptersV2: "0xaeBed45522ed82333Def55E4eB530948039391F5",
  lockV2CheckV2: "0x7E10Eb55c35FA565A0aDE2F0D88592358e9E9ecc",
  credit: "0xCb8Edf7506D51c80A49F55738EeE19c44f37c245",
} as const satisfies Record<string, Address>;

/** The pool of private AI credit that the adapter `credit` buys from, its server, and the terms both hold to. */
export const creditPool = {
  address: "0xBf9D8893432b55744c4B5bd6447C76D421b7B8e7",
  server: "https://credit.mortiseagentvault.xyz",
  /** The pool's own block, where its deposits start. */
  fromBlock: 148319439,
  /** What one session may cost at most, and what one purchase holds at least, in USDG's smallest unit. */
  cap: 2_000_000n,
  /** What one purchase holds at most. */
  limit: 25_000_000n,
  /** Percent the server adds to what a session's calls cost. */
  fee: 6,
} as const;

/** The block of the first Mortise deployment transaction, where log queries can start. */
export const deployBlock = 127492191n;

/** The block of the quantum lock's deployment, where queries for HSS keys can start. */
export const quantumDeployBlock = 129077011n;

/** A block at or before MortiseAgentLeaseFactory's deployment, where queries for created leases can start. */
export const leaseFactoryDeployBlock = 131087713n;

/** A block at or before MortiseCosignedAgentFactory's deployment, where queries for co-signed agents can start. */
export const cosignedAgentsDeployBlock = 131087713n;

/** The block of MortiseRestoreCounter's deployment, where queries for numbered restores can start. */
export const restoreCounterDeployBlock = 131087750n;

/** The block of Lock v2's deployment, where queries for its keys can start. */
export const lockV2DeployBlock = 132182618n;

/**
 * The contracts that work with one version of the quantum lock: a vault uses the signer, timelock, check, factory
 * and tanks of the lock it has installed.
 */
export const lockSets = {
  v1: {
    version: 1,
    lock: mortise.quantumLock,
    signer: mortise.quantumSigner,
    timelock: mortise.quantumTimelock,
    check: mortise.quantumCheck,
    setup: mortise.quantumSetup,
    factory: mortise.quantumFactory,
    gasTanks: mortise.gasTanks,
    exitTanks: mortise.exitTanks,
  },
  v2: {
    version: 2,
    lock: mortise.lockV2,
    signer: mortise.lockV2Signer,
    timelock: mortise.lockV2Timelock,
    // The second instance counts only Lock v2 guardians (GHSA-mwjf-q7mj-v92q); lockV2Check also accepts first-lock ones.
    check: mortise.lockV2CheckV2,
    setup: mortise.lockV2Setup,
    factory: mortise.lockV2Factory,
    gasTanks: mortise.gasTanksV2,
    exitTanks: mortise.exitTanksV2,
  },
} as const;

export type LockSet = (typeof lockSets)[keyof typeof lockSets];

/** A block at or before X402PayerAdapter's deployment, where queries for its listed payees can start. */
export const x402PayerDeployBlock = 133440185n;

/** The block of MortiseCallAdapterFactory's deployment, where queries for call adapter access can start. */
export const callAdaptersDeployBlock = 134520342n;

/** The block of MortiseAgentLeaseFactoryV2's deployment, where queries for its leases can start. */
export const leaseFactoryV2DeployBlock = 135363485n;

/** The block of MortiseCallAdapterFactoryV2's deployment. */
export const callAdaptersV2DeployBlock = 135363505n;

/**
 * Adapters the app and the MCP server no longer offer: the Sushi adapter, and the first 1inch adapter, whose
 * unoswap path oneInchV2 leaves out. A vault that still lets an actor use one can take that access away with
 * retiredAccess.
 */
export const retiredAdapters = { sushi: mortise.sushi, oneInch: mortise.oneInch } as const;

/** Contracts Mortise builds on. */
export const external = {
  entryPoint: "0x0000000071727De22E5E9d8BAf0edAc6f37da032",
  safe7579: "0x7579d6Dd6F1e9F57729a59049174ed6Fd7fC0003",
  weth: "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73",
  permit2: "0x000000000022D473030F116dDEE9F6B43aC78BA3",
} as const satisfies Record<string, Address>;

/** ETH, wherever Mortise takes a token address. */
export const ETH: Address = "0x0000000000000000000000000000000000000000";
