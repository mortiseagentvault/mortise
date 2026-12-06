// The quantum agents' code hashes the SDK tells versions by, recomputed from the built contracts with no chain:
// each agent's code with its one immutable, the Gate, filled in as the factories deploy it.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { keccak256, type Hex } from "viem";
import { QUANTUM_AGENT_CODE_HASHES, mortise } from "@mortiseagentvault/sdk";

function deployedHash(file: string): Hex {
  const artifact = JSON.parse(readFileSync(new URL(`../../out/${file}`, import.meta.url), "utf8"));
  const code = artifact.deployedBytecode.object.slice(2) as string;
  const refs = Object.values(artifact.deployedBytecode.immutableReferences) as { start: number; length: number }[][];
  assert.equal(refs.length, 1, `${file} should have one immutable, the Gate`);
  const word = mortise.gate.slice(2).toLowerCase().padStart(64, "0");
  let filled = code;
  for (const { start, length } of refs[0]!) {
    assert.equal(length, 32);
    filled = filled.slice(0, start * 2) + word + filled.slice((start + length) * 2);
  }
  assert.equal(filled.length, code.length);
  return keccak256(`0x${filled}`);
}

test("the SDK's quantum agent code hashes match the built contracts", () => {
  assert.equal(deployedHash("MortiseQuantumAgent.sol/MortiseQuantumAgent.json"), QUANTUM_AGENT_CODE_HASHES.v1);
  assert.equal(deployedHash("MortiseCosignedAgent.sol/MortiseCosignedAgent.json"), QUANTUM_AGENT_CODE_HASHES["v1.1"]);
});
