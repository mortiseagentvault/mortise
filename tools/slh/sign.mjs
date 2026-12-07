// SLH-DSA-SHA2-128s test signer for the forge tests (vm.ffi), using @noble/post-quantum, an implementation
// independent of the on-chain verifier.
// Usage: node tools/slh/sign.mjs <seed: 48 bytes hex> <context hex> <message hex>
// Prints abi.encode(bytes publicKey, bytes signature). Signing is deterministic (no extra entropy).
import { slh_dsa_sha2_128s } from "@noble/post-quantum/slh-dsa.js";

const hex = (s) => Uint8Array.from(Buffer.from(s.replace(/^0x/, ""), "hex"));
const [seed, context, message] = process.argv.slice(2).map(hex);
if (seed.length !== 48) throw new Error("seed must be 48 bytes");

const { secretKey, publicKey } = slh_dsa_sha2_128s.keygen(seed);
const signature = slh_dsa_sha2_128s.sign(message, secretKey, { context, extraEntropy: false });

const word = (n) => n.toString(16).padStart(64, "0");
const padded = (b) => Buffer.from(b).toString("hex").padEnd(Math.ceil(b.length / 32) * 64, "0");
const head = word(64) + word(64 + 32 + Math.ceil(publicKey.length / 32) * 32);
process.stdout.write("0x" + head + word(publicKey.length) + padded(publicKey) + word(signature.length) + padded(signature));
