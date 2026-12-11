// The call kind's step conversion, offline: typed values become exactly the words the signature takes, and anything
// that would change a value on the way (a wrong width, a range overflow, a mistyped digit) is refused.
import assert from "node:assert/strict";
import { test } from "node:test";
import { encodeAbiParameters } from "viem";
import { callStepOf } from "../src/actions.ts";

test("call steps by signature encode each type, and refuse values that do not fit it exactly", () => {
  const step = callStepOf({ spec: 3, value: "5", signature: "f(uint8,int16,bool,address,bytes4)", values: ["255", "-300", "true", "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73", "0x12345678"] });
  assert.deepEqual(step, {
    spec: 3,
    value: 5n,
    args: encodeAbiParameters(
      [{ type: "uint8" }, { type: "int16" }, { type: "bool" }, { type: "address" }, { type: "bytes4" }],
      [255, -300, true, "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73", "0x12345678"],
    ),
  });
  assert.deepEqual(callStepOf({ spec: 0, signature: "poke()", values: [] }), { spec: 0, value: 0n, args: "0x" });
  assert.deepEqual(callStepOf({ spec: 1, args: "0xabcd" }), { spec: 1, value: 0n, args: "0xabcd" });
  const refused: [string, (string | boolean)[], RegExp][] = [
    ["f(uint8)", ["256"], /./],
    ["f(uint8)", ["-1"], /./],
    ["f(int8)", ["128"], /./],
    ["f(uint256)", ["0x10"], /decimal string/],
    ["f(uint256)", ["+1"], /decimal string/],
    ["f(bool)", ["True"], /true or false/],
    ["f(bytes4)", ["0x1234567"], /exactly 8 hex digits/],
    ["f(bytes4)", ["0x123456"], /exactly 8 hex digits/],
    ["f(bytes32)", [`0x${"1".repeat(63)}`], /exactly 64 hex digits/],
    ["f(address)", ["0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD7"], /exactly 40 hex digits/],
    ["f(string)", ["a"], /raw words in args/],
    ["f(uint256[2])", ["1"], /raw words in args/],
    ["f(uint256,uint256)", ["1"], /takes 2 arguments, 1 given/],
  ];
  for (const [signature, values, why] of refused) assert.throws(() => callStepOf({ spec: 0, signature, values }), why, `${signature} ${values.join(",")}`);
  assert.throws(() => callStepOf({ spec: 0, signature: "f()", values: [], args: "0x" }), /not both/);
  assert.throws(() => callStepOf({ spec: 0, values: ["1"] }), /need the signature/);
  assert.throws(() => callStepOf({ spec: 0 }), /give signature and values, or args/);
});
