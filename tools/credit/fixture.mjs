// Signs the notes that credit-host's `vector` prints, for the credit pool's tests, as the server would: every state
// after the first, and a closing of every state at what is left of it. Uses @noble/post-quantum, an implementation
// independent of the on-chain verifier. Reads the notes on stdin, writes the fixture on stdout.
import { readFileSync } from "node:fs";
import { keccak_256 } from "@noble/hashes/sha3.js";
import { slh_dsa_sha2_128s } from "@noble/post-quantum/slh-dsa.js";

const bytes = (s) => Uint8Array.from(Buffer.from(s.replace(/^0x/, ""), "hex"));
const hex = (b) => "0x" + Buffer.from(b).toString("hex");
const word = (n) => BigInt(n).toString(16).padStart(64, "0");
const text = (s) => new TextEncoder().encode(s);

const { secretKey, publicKey } = slh_dsa_sha2_128s.keygen(new Uint8Array(48).fill(7));
const sign = (message, context) =>
  hex(slh_dsa_sha2_128s.sign(message, secretKey, { context: text(context), extraEntropy: false }));

const pool = JSON.parse(readFileSync(0, "utf8"));
pool.signingKey = hex(publicKey);
pool.notes.forEach((note, index) => {
  note.states.forEach((state, k) => {
    const left = state.amount - state.cost;
    const closing = keccak_256(bytes(pool.domain + word(index) + word(left)));
    state.closeSignature = sign(closing, "mortise.credit.close");
    state.signature = k === 0 ? "0x" : sign(bytes(state.signed), "mortise.credit.state");
  });
});
process.stdout.write(JSON.stringify(pool));
