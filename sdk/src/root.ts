import { encodeAbiParameters, keccak256, type Address, type Hex } from "viem";

/** One key of a vault's root: an ECDSA signer or a WebAuthn passkey (P-256 public key). */
export type RootMember =
  | { type: "ecdsa"; signer: Address }
  | { type: "passkey"; x: Hex; y: Hex };

/** A vault's root: one to ten keys and how many of them must sign. */
export interface Root {
  members: RootMember[];
  threshold: number;
}

const ZERO32: Hex = "0x0000000000000000000000000000000000000000000000000000000000000000";
const ZERO_ADDRESS: Address = "0x0000000000000000000000000000000000000000";

const memberTuple = {
  type: "tuple[]",
  components: [
    { name: "keyType", type: "uint8" },
    { name: "signer", type: "address" },
    { name: "x", type: "bytes32" },
    { name: "y", type: "bytes32" },
  ],
} as const;

function toMember(m: RootMember) {
  return m.type === "ecdsa"
    ? { keyType: 1, signer: m.signer, x: ZERO32, y: ZERO32 }
    : { keyType: 2, signer: ZERO_ADDRESS, x: m.x, y: m.y };
}

/** The bytes MortiseRootValidator takes as a root: abi.encode(Member[] members, uint256 threshold). */
export function encodeRoot(root: Root): Hex {
  const n = root.members.length;
  if (n < 1 || n > 10) throw new Error("a root has one to ten keys");
  if (!Number.isInteger(root.threshold) || root.threshold < 1 || root.threshold > n) {
    throw new Error("the threshold must be between 1 and the number of keys");
  }
  return encodeAbiParameters([memberTuple, { type: "uint256" }], [root.members.map(toMember), BigInt(root.threshold)]);
}

/** The hash guardians approve and RecoveryReady reports for a new root. */
export function rootHash(root: Root): Hex {
  return keccak256(encodeRoot(root));
}

// P-256 group order; Solady's WebAuthn accepts only the low-s form.
const P256_N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n;

/**
 * A passkey member's signature: abi.encode(WebAuthnAuth) as Solady's WebAuthn decodes it. The assertion must
 * be over the hash being signed (the userOp hash) as its challenge, with user verification.
 */
export function encodePasskeySignature(a: { authenticatorData: Hex; clientDataJSON: string; r: bigint; s: bigint }): Hex {
  // Byte offsets, as the contract reads them; string indices would count UTF-16 units instead.
  const json = new TextEncoder().encode(a.clientDataJSON);
  const challengeIndex = byteIndexOf(json, '"challenge":"');
  const typeIndex = byteIndexOf(json, '"type":"');
  if (challengeIndex < 0 || typeIndex < 0) throw new Error("clientDataJSON has no challenge or type");
  const s = a.s > P256_N / 2n ? P256_N - a.s : a.s;
  return encodeAbiParameters(
    [
      {
        type: "tuple",
        components: [
          { name: "authenticatorData", type: "bytes" },
          { name: "clientDataJSON", type: "string" },
          { name: "challengeIndex", type: "uint256" },
          { name: "typeIndex", type: "uint256" },
          { name: "r", type: "bytes32" },
          { name: "s", type: "bytes32" },
        ],
      },
    ],
    [
      {
        authenticatorData: a.authenticatorData,
        clientDataJSON: a.clientDataJSON,
        challengeIndex: BigInt(challengeIndex),
        typeIndex: BigInt(typeIndex),
        r: `0x${a.r.toString(16).padStart(64, "0")}`,
        s: `0x${s.toString(16).padStart(64, "0")}`,
      },
    ],
  );
}

function byteIndexOf(haystack: Uint8Array, needle: string): number {
  const n = new TextEncoder().encode(needle);
  outer: for (let i = 0; i + n.length <= haystack.length; i++) {
    for (let j = 0; j < n.length; j++) if (haystack[i + j] !== n[j]) continue outer;
    return i;
  }
  return -1;
}

/** A one-key ECDSA root. */
export function singleKeyRoot(signer: Address): Root {
  return { members: [{ type: "ecdsa", signer }], threshold: 1 };
}

/**
 * The signature MortiseRootValidator expects from a root. A one-key root takes that key's signature as is.
 * A larger root takes abi.encode(MemberSignature[]) with strictly increasing member indices.
 */
export function encodeRootSignature(root: Root, signatures: { index: number; signature: Hex }[]): Hex {
  if (root.members.length === 1) {
    const only = signatures[0];
    if (signatures.length !== 1 || !only || only.index !== 0) throw new Error("a one-key root takes one signature");
    return only.signature;
  }
  const sorted = [...signatures].sort((a, b) => a.index - b.index);
  sorted.forEach((s, i) => {
    if (s.index < 0 || s.index >= root.members.length) throw new Error(`no root member ${s.index}`);
    if (i > 0 && sorted[i - 1]!.index === s.index) throw new Error(`member ${s.index} signed twice`);
  });
  if (sorted.length < root.threshold) throw new Error(`the root needs ${root.threshold} signatures`);
  return encodeAbiParameters(
    [{ type: "tuple[]", components: [{ name: "index", type: "uint256" }, { name: "signature", type: "bytes" }] }],
    [sorted.map((s) => ({ index: BigInt(s.index), signature: s.signature }))],
  );
}
