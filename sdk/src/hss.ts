import { hkdf } from "@noble/hashes/hkdf";
import { sha256 } from "@noble/hashes/sha2";
import { entropyToMnemonic, generateMnemonic, mnemonicToEntropy, mnemonicToSeedSync, validateMnemonic } from "@scure/bip39";
import { wordlist } from "@scure/bip39/wordlists/english";
import { bytesToHex, hexToBytes, type Hex } from "viem";

/**
 * HSS (RFC 8554, NIST SP 800-208) with the parameters of MortiseQuantumLock and MortiseQuantumAgent: two levels of
 * LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W4, so 2^20 one-time keys. The signature layout, the child key derivation
 * and the randomizers are those of the K43 live proof (k43live.py), so a key made there signs the same way here.
 */
export const HSS = {
  levels: 2,
  lmsType: 6,
  otsType: 3,
  capacity: 1 << 20,
  /** The last indices only rotate the key, on the lock and on the agent. */
  reserved: 1024,
  signatureBytes: 5076,
} as const;

const H = 10;
const LEAVES = 1 << H;
const W = 4;
const P = 67;
const LS = 4;
const N = 32;
const D_PBLC = 0x8080;
const D_MESG = 0x8181;
const D_LEAF = 0x8282;
const D_INTR = 0x8383;

/** The private part of an HSS key: the top tree's identifier and seed (RFC 8554 Appendix A). */
export interface HssKey {
  ident: Uint8Array;
  seed: Uint8Array;
}

const u32 = (x: number) => new Uint8Array([x >>> 24, (x >>> 16) & 255, (x >>> 8) & 255, x & 255]);
const u16 = (x: number) => new Uint8Array([x >>> 8, x & 255]);

function cat(...parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

const hash = (...parts: Uint8Array[]) => sha256(cat(...parts));

function coef(s: Uint8Array, i: number): number {
  return ((1 << W) - 1) & (s[(i * W) >> 3]! >> (8 - (W * (i % (8 / W)) + W)));
}

function withChecksum(q: Uint8Array): Uint8Array {
  let total = 0;
  for (let i = 0; i < (N * 8) / W; i++) total += (1 << W) - 1 - coef(q, i);
  return cat(q, u16((total << LS) & 0xffff));
}

/** One step of a Winternitz chain: H(I || u32(q) || u16(i) || u8(j) || tmp), on a reused 55-byte buffer. */
class Chain {
  private readonly buf = new Uint8Array(55);
  constructor(ident: Uint8Array, q: number) {
    this.buf.set(ident, 0);
    this.buf.set(u32(q), 16);
  }
  run(i: number, x: Uint8Array, from: number, to: number): Uint8Array {
    this.buf[20] = i >>> 8;
    this.buf[21] = i & 255;
    let tmp = x;
    for (let j = from; j < to; j++) {
      this.buf[22] = j;
      this.buf.set(tmp, 23);
      tmp = sha256(this.buf);
    }
    return tmp;
  }
}

function otsPrivate(ident: Uint8Array, q: number, seed: Uint8Array, i: number): Uint8Array {
  return hash(ident, u32(q), u16(i), new Uint8Array([0xff]), seed);
}

/** One LMS tree with every node kept, so signatures need no hashing beyond the one-time key. */
class LmsTree {
  readonly ident: Uint8Array;
  readonly seed: Uint8Array;
  readonly nodes: Uint8Array[];
  constructor(ident: Uint8Array, seed: Uint8Array) {
    this.ident = ident;
    this.seed = seed;
    this.nodes = new Array<Uint8Array>(2 * LEAVES);
    for (let q = 0; q < LEAVES; q++) {
      const chain = new Chain(ident, q);
      const ys: Uint8Array[] = [];
      for (let i = 0; i < P; i++) ys.push(chain.run(i, otsPrivate(ident, q, seed, i), 0, (1 << W) - 1));
      const k = hash(ident, u32(q), u16(D_PBLC), ...ys);
      this.nodes[LEAVES + q] = hash(ident, u32(LEAVES + q), u16(D_LEAF), k);
    }
    for (let r = LEAVES - 1; r > 0; r--) this.nodes[r] = hash(ident, u32(r), u16(D_INTR), this.nodes[2 * r]!, this.nodes[2 * r + 1]!);
  }

  /** u32(lms type) || u32(ots type) || I || root: 56 bytes. */
  publicKey(): Uint8Array {
    return cat(u32(HSS.lmsType), u32(HSS.otsType), this.ident, this.nodes[1]!);
  }

  sign(q: number, message: Uint8Array, c: Uint8Array): Uint8Array {
    const qh = hash(this.ident, u32(q), u16(D_MESG), c, message);
    const qc = withChecksum(qh);
    const chain = new Chain(this.ident, q);
    const ys: Uint8Array[] = [];
    for (let i = 0; i < P; i++) ys.push(chain.run(i, otsPrivate(this.ident, q, this.seed, i), 0, coef(qc, i)));
    const path: Uint8Array[] = [];
    for (let r = LEAVES + q; r > 1; r >>= 1) path.push(this.nodes[r ^ 1]!);
    return cat(u32(q), u32(HSS.otsType), c, ...ys, u32(HSS.lmsType), ...path);
  }
}

function lmsVerify(pub: Uint8Array, message: Uint8Array, sig: Uint8Array): boolean {
  const otsLen = 4 + N * (P + 1);
  if (pub.length !== 56 || sig.length !== 4 + otsLen + 4 + N * H) return false;
  const view = new DataView(pub.buffer, pub.byteOffset);
  if (view.getUint32(0) !== HSS.lmsType || view.getUint32(4) !== HSS.otsType) return false;
  const ident = pub.subarray(8, 24);
  const s = new DataView(sig.buffer, sig.byteOffset);
  const q = s.getUint32(0);
  if (q >= LEAVES || s.getUint32(4) !== HSS.otsType || s.getUint32(4 + otsLen) !== HSS.lmsType) return false;
  const c = sig.subarray(8, 8 + N);
  const qc = withChecksum(hash(ident, u32(q), u16(D_MESG), c, message));
  const chain = new Chain(ident, q);
  const zs: Uint8Array[] = [];
  for (let i = 0; i < P; i++) zs.push(chain.run(i, sig.subarray(8 + N * (i + 1), 8 + N * (i + 2)), coef(qc, i), (1 << W) - 1));
  let node = LEAVES + q;
  let tmp = hash(ident, u32(node), u16(D_LEAF), hash(ident, u32(q), u16(D_PBLC), ...zs));
  const path = sig.subarray(8 + otsLen);
  for (let i = 0; node > 1; i++, node >>= 1) {
    const sib = path.subarray(N * i, N * (i + 1));
    tmp = node & 1 ? hash(ident, u32(node >> 1), u16(D_INTR), sib, tmp) : hash(ident, u32(node >> 1), u16(D_INTR), tmp, sib);
  }
  return equal(tmp, pub.subarray(24));
}

function equal(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i]! ^ b[i]!;
  return d === 0;
}

/**
 * Verifies an HSS signature with Mortise's parameters against the top public key (quantumId, quantumRoot), as the
 * contracts do, and returns the leaf index it used, or undefined.
 */
export function hssVerify(quantumId: Hex, quantumRoot: Hex, message: Uint8Array, signature: Uint8Array): number | undefined {
  const lmsLen = 4 + 4 + N * (P + 1) + 4 + N * H;
  if (signature.length !== HSS.signatureBytes || new DataView(signature.buffer, signature.byteOffset).getUint32(0) !== 1) return undefined;
  const top = cat(u32(HSS.lmsType), u32(HSS.otsType), hexToBytes(quantumId), hexToBytes(quantumRoot));
  const topSig = signature.subarray(4, 4 + lmsLen);
  const childPub = signature.subarray(4 + lmsLen, 4 + lmsLen + 56);
  const bottomSig = signature.subarray(4 + lmsLen + 56);
  if (!lmsVerify(top, childPub, topSig) || !lmsVerify(childPub, message, bottomSig)) return undefined;
  const q0 = new DataView(topSig.buffer, topSig.byteOffset).getUint32(0);
  const q1 = new DataView(bottomSig.buffer, bottomSig.byteOffset).getUint32(0);
  return q0 * LEAVES + q1;
}

/**
 * Signs with an HSS key. It keeps no record of what it signed: callers go through signWithStore (or keep their own
 * durable record) so that no index ever signs two messages. Building a tree takes about a million SHA-256 calls;
 * the top tree is built once and each bottom tree once per 1,024 signatures.
 */
export class HssSigner {
  private readonly key: HssKey;
  private readonly top: LmsTree;
  private bottom: { q0: number; tree: LmsTree } | undefined;

  constructor(key: HssKey) {
    this.key = key;
    if (key.ident.length !== 16 || key.seed.length !== N) throw new Error("an HSS key is a 16-byte identifier and a 32-byte seed");
    this.top = new LmsTree(key.ident, key.seed);
  }

  /** The key as the lock and the agent store it: quantumId (bytes16) and quantumRoot (bytes32). */
  publicKey(): { quantumId: Hex; quantumRoot: Hex } {
    return { quantumId: bytesToHex(this.key.ident), quantumRoot: bytesToHex(this.top.nodes[1]!) };
  }

  /** The signature at leaf `index` on `message`, checked against the public key before it is returned. */
  sign(index: number, message: Uint8Array): Uint8Array {
    if (!Number.isInteger(index) || index < 0 || index >= HSS.capacity) throw new Error(`no HSS index ${index}`);
    const q0 = Math.floor(index / LEAVES);
    const q1 = index % LEAVES;
    if (this.bottom?.q0 !== q0) {
      const ident = hash(this.key.ident, u32(q0), u16(0xfffe), new Uint8Array([0xff]), this.key.seed).subarray(0, 16);
      const seed = hash(this.key.ident, u32(q0), u16(0xffff), new Uint8Array([0xff]), this.key.seed);
      this.bottom = { q0, tree: new LmsTree(ident, seed) };
    }
    const b = this.bottom.tree;
    const childPub = b.publicKey();
    // Deterministic randomizers: the same message at the same index always gives the same signature.
    const topSig = this.top.sign(q0, childPub, hash(this.key.seed, u32(q0), childPub));
    const sig = cat(u32(1), topSig, childPub, b.sign(q1, message, hash(b.seed, u32(q1), message)));
    const { quantumId, quantumRoot } = this.publicKey();
    if (hssVerify(quantumId, quantumRoot, message, sig) !== index) throw new Error("the HSS signature failed its own check");
    return sig;
  }
}

/** A new 24-word backup phrase (BIP-39, English) for HSS keys. Never a wallet's own phrase. */
export function generateQuantumPhrase(): string {
  return generateMnemonic(wordlist, 256);
}

/**
 * The phrase's 256-bit entropy as a 64-character hex private key: the same secret as the 24 words, for a password
 * manager. It has no checksum, so one wrong character gives another key without a word of warning; check the key
 * against the chain before it signs (the SDK's signing functions refuse a key that is not the contract's current one).
 */
export function quantumHexFromPhrase(phrase: string): string {
  phraseSeed(phrase);
  return bytesToHex(mnemonicToEntropy(phrase.trim().split(/\s+/).join(" "), wordlist)).slice(2);
}

/** The 24-word phrase of a 64-character hex quantum key (quantumHexFromPhrase), with or without 0x. */
export function quantumPhraseFromHex(hex: string): string {
  const h = hex.trim().replace(/^0x/i, "");
  if (!/^[0-9a-fA-F]{64}$/.test(h)) throw new Error("a quantum key in hex must be 64 hex characters");
  return entropyToMnemonic(hexToBytes(`0x${h}`), wordlist);
}

/** A quantum secret as written down: 24 words, or the same secret as a 64-character hex key. Returns the phrase. */
export function quantumPhraseOf(text: string): string {
  const t = text.trim();
  return /^(0x)?[0-9a-fA-F]{64}$/i.test(t) ? quantumPhraseFromHex(t) : t.split(/\s+/).join(" ");
}

function phraseSeed(phrase: string): Uint8Array {
  const words = phrase.trim().split(/\s+/).join(" ");
  if (words.split(" ").length !== 24 || !validateMnemonic(words, wordlist)) throw new Error("the backup phrase must be 24 valid BIP-39 English words");
  return mnemonicToSeedSync(words);
}

const enc = (s: string) => new TextEncoder().encode(s);

/**
 * HSS key number `keyNumber` of a backup phrase. One phrase holds many keys, one per contract and per rotation; a
 * key is used on one contract only (see hssKeyInUse). Fixed for good: changing it would lose every key made with it.
 */
export function hssKeyFromPhrase(phrase: string, keyNumber: number): HssKey {
  if (!Number.isInteger(keyNumber) || keyNumber < 0 || keyNumber > 0xffff) throw new Error("the key number must be 0 to 65535");
  const okm = hkdf(sha256, phraseSeed(phrase), enc("mortise"), enc(`mortise/hss/v1/key/${keyNumber}`), 48);
  return { ident: okm.slice(0, 16), seed: okm.slice(16) };
}

/**
 * The 48-byte seed of SLH-DSA-SHA2-128s key number `keyNumber` of a backup phrase (FIPS 205 key generation takes
 * three 16-byte values). The same phrase holds HSS and SLH-DSA keys under separate labels. Fixed for good, like the
 * HSS keys.
 */
export function slhSeedFromPhrase(phrase: string, keyNumber: number): Uint8Array {
  if (!Number.isInteger(keyNumber) || keyNumber < 0 || keyNumber > 0xffff) throw new Error("the key number must be 0 to 65535");
  return hkdf(sha256, phraseSeed(phrase), enc("mortise"), enc(`mortise/slh-dsa-sha2-128s/v1/key/${keyNumber}`), 48);
}

/**
 * The seed of the phrase's restore chain (restoreChain). It never leaves the device: only values derived from it are
 * revealed, one per restore. Fixed for good, like the HSS keys.
 */
export function restoreChainSeed(phrase: string): Uint8Array {
  return hkdf(sha256, phraseSeed(phrase), enc("mortise"), enc("mortise/restore/v2"), 32);
}

/**
 * The secret the phrase's agent leases are derived from (leaseChain): each lease's renewal chain and kill value come
 * from it and the lease's terms. Fixed for good, like the HSS keys.
 */
export function leaseSecretFromPhrase(phrase: string): Hex {
  return bytesToHex(hkdf(sha256, phraseSeed(phrase), enc("mortise"), enc("mortise/lease/v1"), 32));
}

const SECP256K1_N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;

/**
 * The private key of the phrase's legacy restore counter: the account whose transaction count numbered the restores of
 * the phrase before MortiseRestoreCounter (SDK 0.3). The SDK reads its count to number restores past those, and sends
 * from it only to retire SDK 0.3's records of the phrase (retireLegacyRecords).
 */
export function restoreCounterKey(phrase: string): Hex {
  const k = hkdf(sha256, phraseSeed(phrase), enc("mortise"), enc("mortise/restore/v1"), 32);
  const v = BigInt(bytesToHex(k));
  if (v === 0n || v >= SECP256K1_N) throw new Error("this phrase gives no valid restore key; make a new phrase");
  return bytesToHex(k);
}
