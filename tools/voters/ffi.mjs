// For the fork tests (vm.ffi): builds the tree for `proposal` and `voter:weight` arguments and prints
// abi.encode(bytes32 root, uint256 total, address[] voters, uint256[] weights, bytes32[][] proofs).
import { encodeAbiParameters } from "viem";
import { build } from "./merkle.mjs";

const [proposal, ...args] = process.argv.slice(2);
const t = build(
  proposal,
  args.map((a) => {
    const [voter, weight] = a.split(":");
    return { voter, weight };
  }),
);
process.stdout.write(
  encodeAbiParameters(
    [{ type: "bytes32" }, { type: "uint256" }, { type: "address[]" }, { type: "uint256[]" }, { type: "bytes32[][]" }],
    [t.root, t.total, t.entries.map((e) => e.voter), t.entries.map((e) => e.weight), t.entries.map((e) => e.proof)],
  ),
);
