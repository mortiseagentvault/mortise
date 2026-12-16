// Merkle tree for MortiseVoterRewards: leaf = keccak256(bytes.concat(keccak256(abi.encode(proposal, voter, weight)))),
// pairs hashed in sorted order (solady MerkleProofLib), an odd node carried up to the next level unchanged.
import { concat, encodeAbiParameters, getAddress, keccak256 } from "viem";

const LEAF = [{ type: "bytes32" }, { type: "address" }, { type: "uint256" }];

export function leaf(proposal, voter, weight) {
  return keccak256(concat([keccak256(encodeAbiParameters(LEAF, [proposal, getAddress(voter), BigInt(weight)]))]));
}

function pair(a, b) {
  return BigInt(a) < BigInt(b) ? keccak256(concat([a, b])) : keccak256(concat([b, a]));
}

/** entries: [{ voter, weight }] with distinct voters. Returns { root, total, entries: [{ voter, weight, leaf, proof }] }. */
export function build(proposal, entries) {
  if (!/^0x[0-9a-fA-F]{64}$/.test(proposal)) throw new Error(`proposal id is not 32 bytes: ${proposal}`);
  if (entries.length === 0) throw new Error("no voters");
  const seen = new Set();
  const rows = entries
    .map((e) => {
      const voter = getAddress(e.voter);
      const weight = BigInt(e.weight);
      if (weight <= 0n) throw new Error(`weight of ${voter} is not positive`);
      if (seen.has(voter)) throw new Error(`${voter} appears twice`);
      seen.add(voter);
      return { voter, weight, leaf: leaf(proposal, voter, weight), proof: [] };
    })
    .sort((a, b) => (BigInt(a.leaf) < BigInt(b.leaf) ? -1 : 1));

  // index[i] = position of row i in the current level
  let level = rows.map((r) => r.leaf);
  let index = rows.map((_, i) => i);
  while (level.length > 1) {
    const next = [];
    for (let i = 0; i < level.length; i += 2) next.push(i + 1 < level.length ? pair(level[i], level[i + 1]) : level[i]);
    for (let r = 0; r < rows.length; r++) {
      const at = index[r];
      const sib = at ^ 1;
      if (sib < level.length) rows[r].proof.push(level[sib]);
      index[r] = at >> 1;
    }
    level = next;
  }
  const root = level[0];
  for (const r of rows) {
    if (verify(r.proof, root, r.leaf) !== true) throw new Error(`proof of ${r.voter} does not verify`);
  }
  return { root, total: rows.reduce((s, r) => s + r.weight, 0n), entries: rows };
}

/** Same as solady MerkleProofLib.verify. */
export function verify(proof, root, leafHash) {
  let h = leafHash;
  for (const p of proof) h = pair(h, p);
  return h.toLowerCase() === root.toLowerCase();
}
