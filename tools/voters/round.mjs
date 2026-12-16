// Builds the payout of one closed Mortise Bench vote for MortiseVoterRewards and writes it to a JSON file.
// Reads the vote from the Snapshot hub, then the holder file the vote's api strategy counted, then each voter's MORTISE
// balance on chain at the block that file was built at, and checks all three agree before anyone is paid.
// Read-only: sends nothing.
//
// usage: ALCHEMY_RPC=... node tools/voters/round.mjs <proposalId> <rewards> <out.json> [excluded,addresses]
// With PREVIEW=1 an open vote is read as it stands now, to check the votes and weights before it closes; the file it
// writes is marked as a preview and is never posted.
import { writeFileSync } from "node:fs";
import { createPublicClient, formatEther, formatUnits, getAddress, http, isAddress, parseAbi } from "viem";
import { build } from "./merkle.mjs";

const HUB = "https://hub.snapshot.org/graphql";
const SCORES_BASE = "https://raw.githubusercontent.com/mortiseagentvault/mortise/main/bench";
// Both hosts are called under a name, so the bot is identifiable in their logs.
const AGENT = "mortise-voter-rewards/1.0";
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
  let res;
  try {
    res = await fetch(HUB, {
      method: "POST",
      headers: { "content-type": "application/json", "user-agent": AGENT },
      body: JSON.stringify({ query, variables }),
    });
  } catch (e) {
    stop(`cannot reach the Snapshot hub: ${e.message}`);
  }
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
if (s.name !== "api") stop(`the vote's strategy is ${s.name}, not api`);
if (s.params?.api !== SCORES_BASE) stop(`the strategy reads ${s.params?.api}, not ${SCORES_BASE}`);
if (s.params?.symbol !== "MORTISE") stop(`the strategy counts ${s.params?.symbol}, not MORTISE`);
if (s.network && String(s.network) !== String(CHAIN_ID)) stop(`the strategy reads chain ${s.network}`);
// The file name carries the block it was built at; that block, not the proposal's own snapshot, is what was counted.
const file = String(s.params?.strategy ?? "");
const named = /^scores-([0-9]{1,15})\.json$/.exec(file);
if (!named) stop(`the strategy file is ${file}, not scores-<block>.json`);
const block = BigInt(named[1]);

let got;
try {
  got = await fetch(`${SCORES_BASE}/${file}`, { headers: { "user-agent": AGENT } });
} catch (e) {
  stop(`cannot reach the holder file: ${e.message}`);
}
if (!got.ok) stop(`the holder file answered HTTP ${got.status}`);
const scored = await got.json();
if (!Array.isArray(scored?.score)) stop("the holder file has no score list");
const scores = new Map();
let sum = 0n;
for (const e of scored.score) {
  if (!isAddress(e?.address ?? "")) stop(`the holder file has an entry that is not an address: ${e?.address}`);
  if (!/^[0-9]+$/.test(String(e?.score))) stop(`${e.address}: the holder file score is not a whole number`);
  const who = getAddress(e.address);
  if (scores.has(who)) stop(`${who} appears twice in the holder file`);
  scores.set(who, BigInt(e.score));
  sum += BigInt(e.score);
}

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
const ERC20 = parseAbi([
  "function balanceOf(address) view returns (uint256)",
  "function decimals() view returns (uint8)",
  "function totalSupply() view returns (uint256)",
]);
const REWARDS = parseAbi([
  "function pot() view returns (uint256)",
  "function LAUNCH() view returns (address)",
  "function roundOf(bytes32) view returns ((bytes32 root, uint256 totalWeight, uint256 amount, uint256 paid, uint64 payableAt, bool expired))",
]);
const decimals = await client.readContract({ address: MORTISE, abi: ERC20, functionName: "decimals" });
if (s.params?.decimals !== undefined && Number(s.params.decimals) !== Number(decimals))
  stop(`the strategy counts ${s.params.decimals} decimals, MORTISE has ${decimals}`);
const supply = await client.readContract({ address: MORTISE, abi: ERC20, functionName: "totalSupply", blockNumber: block });
if (sum !== supply) stop(`the holder file adds up to ${sum}, MORTISE's supply at block ${block} is ${supply}`);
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
  const inFile = scores.get(voter) ?? 0n;
  if (inFile !== weight) stop(`${voter}: the holder file has ${inFile}, the chain has ${weight} at block ${block}`);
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
  scoresFile: file,
  scoresBlock: block.toString(),
  proposalSnapshotBlock: String(p.snapshot),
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
console.log(`holder file ${file} at block ${block}, counted MORTISE ${formatUnits(t.total, decimals)}`);
console.log(`root ${t.root}`);
console.log(`pot now ${formatEther(pot)} ETH`);
for (const e of result.voters) console.log(`  ${e.voter} ${formatUnits(BigInt(e.weight), decimals)} MORTISE -> ${formatEther(BigInt(e.payoutAtPotNow))} ETH`);
for (const e of left) console.log(`  not paid: ${e.voter} (${e.why})`);
