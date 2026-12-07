import { slh_dsa_sha2_128s } from "@noble/post-quantum/slh-dsa.js";
import { bytesToHex, hexToBytes, keccak256, type Hex } from "viem";
import { slhSeedFromPhrase } from "./hss.ts";

/** SLH-DSA-SHA2-128s (FIPS 205) as Lock v2 and its verifier take it, with the FIPS 205 contexts the lock signs under. */
export const SLH = {
  publicKeyBytes: 32,
  signatureBytes: 7856,
  /** Context of every signature on a userOp hash. */
  opContext: "mortise/lock/v2/op",
  /** Context of a new key's proof of possession. */
  possessionContext: "mortise/lock/v2/possession",
} as const;

/** A stateless key: it may sign any number of messages, so it keeps no index record. */
export interface SlhKey {
  publicKey: Hex;
  secretKey: Uint8Array;
}

/** SLH-DSA key number `keyNumber` of a backup phrase (see slhSeedFromPhrase). */
export function slhKeyFromPhrase(phrase: string, keyNumber: number): SlhKey {
  const k = slh_dsa_sha2_128s.keygen(slhSeedFromPhrase(phrase, keyNumber));
  return { publicKey: bytesToHex(k.publicKey), secretKey: k.secretKey };
}

/** What Lock v2 stores for a stateless key: keccak256 of its public key. */
export function slhKeyHash(publicKey: Hex): Hex {
  return keccak256(publicKey);
}

/** Signs `message` under a FIPS 205 context, and checks the signature before returning it. */
export function slhSign(key: SlhKey, message: Uint8Array, context: string): Hex {
  const ctx = new TextEncoder().encode(context);
  const sig = slh_dsa_sha2_128s.sign(message, key.secretKey, { context: ctx });
  if (!slh_dsa_sha2_128s.verify(sig, message, hexToBytes(key.publicKey), { context: ctx })) throw new Error("the SLH-DSA signature failed its own check");
  return bytesToHex(sig);
}
