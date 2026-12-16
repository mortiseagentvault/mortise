// Builds the payout of one closed Mortise Bench vote for MortiseVoterRewards and writes it to a JSON file.
// Reads the vote from the Snapshot hub, then each voter's MORTISE balance at the vote's snapshot block from the chain
// (the same number Snapshot's erc20-balance-of strategy counts, as an exact integer), and checks the two agree.
// Read-only: sends nothing.
//
// usage: ALCHEMY_RPC=... node tools/voters/round.mjs <proposalId> <rewards> <out.json> [excluded,addresses]
// With PREVIEW=1 an open vote is read as it stands now, to check the votes and weights before it closes; the file it
// writes is marked as a preview and is never posted.
import { writeFileSync } from "node:fs";
import { createPublicClient, formatEther, formatUnits, getAddress, http, isAddress, parseAbi } from "viem";
import { build } from "./merkle.mjs";

const HUB = "https://hub.snapshot.org/graphql";
const SPACE = "mortise.eth";
const MORTISE = "0x616a037Cc0fC9B32DC039112D9c8876045abbCd0";
const CHAIN_ID = 4663;
const PAGE = 1000;

const [proposal, rewardsArg, out, excludedArg = ""] = process.argv.slice(2);
const PREVIEW = process.env.PREVIEW === "1";
const stop = (why) => {
  console.error(`STOPPED: ${why}`);
  process.exit(1);
};
if (!/^0x[0-9a-f]{64}$/.test(proposal ?? "")) stop("the proposal id must be 0x and 64 lowercase hex digits");
if (!isAddress(rewardsArg ?? "")) stop("the rewards address is not an address");
if (!out) stop("no output file");
if (!process.env.ALCHEMY_RPC) stop("ALCHEMY_RPC is not set");
const rewards = getAddress(rewardsArg);
const excluded = new Set(
  excludedArg
    .split(",")
    .map((a) => a.trim())
    .filter(Boolean)
    .map((a) => {
      if (!isAddress(a)) stop(`excluded entry is not an address: ${a}`);
      return getAddress(a);
    }),
);

async function hub(query, variables) {
  const res = await fetch(HUB, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ query, variables }),
  });
  if (!res.ok) stop(`Snapshot hub answered HTTP ${res.status}`);
  const body = await res.json();
  if (body.errors) stop(`Snapshot hub error: ${JSON.stringify(body.errors).slice(0, 300)}`);
  return body.data;
}

const { proposal: p } = await hub(
  `query($id: String!) { proposal(id: $id) { id state snapshot start end network type votes
     space { id } strategies { name network params } } }`,
  { id: proposal },
);
if (!p) stop(`no proposal ${proposal} on the Snapshot hub`);
if (p.space?.id !== SPACE) stop(`the proposal is in ${p.space?.id}, not ${SPACE}`);
if (p.state !== "closed" && !(PREVIEW && p.state === "active")) stop(`the vote is ${p.state}, not closed`);
if (String(p.network) !== String(CHAIN_ID)) stop(`the vote counts chain ${p.network}, not ${CHAIN_ID}`);
if (p.strategies.length !== 1) stop(`the vote has ${p.strategies.length} strategies, not one`);
const s = p.strategies[0];
if (s.name !== "erc20-balance-of" || String(s.params?.address).toLowerCase() !== MORTISE.toLowerCase())
  stop(`the vote's strategy is ${s.name} on ${s.params?.address}, not erc20-balance-of on MORTISE`);
if (s.network && String(s.network) !== String(CHAIN_ID)) stop(`the strategy reads chain ${s.network}`);
const block = BigInt(p.snapshot);

const votes = [];
for (let skip = 0; ; skip += PAGE) {
  if (skip > 5000) stop("more than 5000 votes: page by creation time instead");
  const { votes: page } = await hub(
    `query($id: String!, $first: Int!, $skip: Int!) {
       votes(first: $first, skip: $skip, where: { proposal: $id }, orderBy: "created", orderDirection: asc) { voter vp } }`,
    { id: proposal, first: PAGE, skip },
  );
  votes.push(...page);
  if (page.length < PAGE) break;
}
if (votes.length !== p.votes) stop(`read ${votes.length} votes, the hub counts ${p.votes}`);

const client = createPublicClient({ transport: http(process.env.ALCHEMY_RPC, { batch: true, retryCount: 3 }) });
if ((await client.getChainId()) !== CHAIN_ID) stop("the RPC is not Robinhood Chain");
const ERC20 = parseAbi(["function balanceOf(address) view returns (uint256)", "function decimals() view returns (uint8)"]);
const REWARDS = parseAbi([
  "function pot() view returns (uint256)",
  "function LAUNCH() view returns (address)",
  "function roundOf(bytes32) view returns ((bytes32 root, uint256 totalWeight, uint256 amount, uint256 paid, uint64 payableAt, bool expired))",
]);
const decimals = await client.readContract({ address: MORTISE, abi: ERC20, functionName: "decimals" });
if (s.params?.decimals !== undefined && Number(s.params.decimals) !== Number(decimals))
  stop(`the strategy counts ${s.params.decimals} decimals, MORTISE has ${decimals}`);
const launch = await client.readContract({ address: rewards, abi: REWARDS, functionName: "LAUNCH" });
excluded.add(getAddress(launch));

const entries = [];
const left = [];
const seen = new Set();
for (const v of votes) {
  const voter = getAddress(v.voter);
  if (seen.has(voter)) stop(`${voter} voted twice in the hub data`);
  seen.add(voter);
  const weight = await client.readContract({
    address: MORTISE,
    abi: ERC20,
    functionName: "balanceOf",
    args: [voter],
    blockNumber: block,
  });
  const onChain = Number(formatUnits(weight, decimals));
  if (Math.abs(onChain - Number(v.vp)) > 1e-6 * Math.max(1, Number(v.vp)))
    stop(`${voter}: Snapshot counted ${v.vp}, the chain has ${onChain} at block ${block}`);
  if (excluded.has(voter)) left.push({ voter, weight: weight.toString(), why: "excluded" });
  else if (weight === 0n) left.push({ voter, weight: "0", why: "no MORTISE at the snapshot block" });
  else entries.push({ voter, weight });
}
if (entries.length === 0) stop("no voter to pay");

const round = await client.readContract({ address: rewards, abi: REWARDS, functionName: "roundOf", args: [proposal] });
if (round.root !== `0x${"0".repeat(64)}` || round.expired) stop("this vote already has a round in the contract");
const pot = await client.readContract({ address: rewards, abi: REWARDS, functionName: "pot" });

const t = build(proposal, entries);
const result = {
  ...(PREVIEW ? { preview: true, state: p.state } : {}),
  proposal,
  snapshotBlock: block.toString(),
  end: p.end,
  rewards,
  root: t.root,
  totalWeight: t.total.toString(),
  potNow: pot.toString(),
  voters: t.entries.map((e) => ({
    voter: e.voter,
    weight: e.weight.toString(),
    payoutAtPotNow: ((pot * e.weight) / t.total).toString(),
    proof: e.proof,
  })),
  notPaid: left,
};
writeFileSync(out, JSON.stringify(result, null, 2) + "\n", { mode: 0o644 });
console.log(`vote ${proposal}: ${votes.length} votes, ${entries.length} paid, ${left.length} not paid`);
console.log(`snapshot block ${block}, counted MORTISE ${formatUnits(t.total, decimals)}`);
console.log(`root ${t.root}`);
console.log(`pot now ${formatEther(pot)} ETH`);
for (const e of result.voters) console.log(`  ${e.voter} ${formatUnits(BigInt(e.weight), decimals)} MORTISE -> ${formatEther(BigInt(e.payoutAtPotNow))} ETH`);
for (const e of left) console.log(`  not paid: ${e.voter} (${e.why})`);
