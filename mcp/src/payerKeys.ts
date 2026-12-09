import { closeSync, fsyncSync, linkSync, mkdirSync, openSync, readFileSync, readdirSync, renameSync, statSync, unlinkSync, writeSync } from "node:fs";
import { join } from "node:path";
import { getAddress, isHex, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import type { X402PayerLast } from "@mortiseagentvault/sdk";

/**
 * The one-time x402 payer keys of this agent, one file per key, named by its address, readable by its owner only,
 * each with the record of its last payment and the vault that funded it. The record is written before the key and
 * before the vault funds the key, and nothing is deleted here: the key refunds a payment the seller did not collect,
 * some sellers tie credits, refunds and rented machines to the key that paid, and the record keeps the key from being
 * funded or refunded while that payment is open. A key is held by one payment or refund at a time, also across
 * servers that share the directory, through a `<address>.busy` file made exclusively for the length of the operation.
 */
export function payerKeyStore(dir: string, vault: Address) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const st = statSync(dir);
  if (!st.isDirectory()) throw new Error("MORTISE_X402_KEY_DIR is not a directory");
  if ((st.mode & 0o077) !== 0) throw new Error("MORTISE_X402_KEY_DIR is open to other users; run chmod 700 on it");
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) throw new Error("MORTISE_X402_KEY_DIR belongs to another user");
  const file = (payer: Address) => join(dir, `${getAddress(payer)}.key`);
  const lastFile = (payer: Address) => join(dir, `${getAddress(payer)}.last`);
  const busyFile = (payer: Address) => join(dir, `${getAddress(payer)}.busy`);
  const owned = (path: string, what: string) => {
    const f = statSync(path, { throwIfNoEntry: false });
    if (!f?.isFile()) return false;
    if ((f.mode & 0o077) !== 0) throw new Error(`the ${what} is open to other users; run chmod 600 on it`);
    return true;
  };
  return {
    /** Records a key; refuses to overwrite one. */
    save(key: Hex): Address {
      const payer = privateKeyToAccount(key).address;
      write(dir, file(payer), key, true);
      return payer;
    },
    load(payer: Address): Hex {
      if (!owned(file(payer), `key file of ${payer}`)) throw new Error(`no payer key for ${payer} in MORTISE_X402_KEY_DIR`);
      const key = readFileSync(file(payer), "utf8").trim() as Hex;
      if (!isHex(key) || key.length !== 66 || privateKeyToAccount(key).address !== getAddress(payer)) {
        throw new Error(`the key file of ${payer} does not hold its key`);
      }
      return key;
    },
    /** Records the payment a key is about to make for this vault, replacing the one before. */
    saveLast(payer: Address, last: X402PayerLast) {
      write(dir, lastFile(payer), JSON.stringify({ vault, nonce: last.nonce, validBefore: last.validBefore.toString() }), false);
    },
    /** The key's last payment; refused for a key without a record or one that paid for another vault. */
    loadLast(payer: Address): X402PayerLast {
      if (!owned(lastFile(payer), `payment record of ${payer}`)) throw new Error(`there is no record of the last payment of ${payer}`);
      let r: { vault?: unknown; nonce?: unknown; validBefore?: unknown };
      try {
        r = JSON.parse(readFileSync(lastFile(payer), "utf8"));
      } catch {
        throw new Error(`the payment record of ${payer} is not readable`);
      }
      if (typeof r.nonce !== "string" || !isHex(r.nonce) || r.nonce.length !== 66 || typeof r.validBefore !== "string" || !/^\d+$/.test(r.validBefore)) {
        throw new Error(`the payment record of ${payer} is not readable`);
      }
      if (typeof r.vault !== "string" || r.vault.toLowerCase() !== vault.toLowerCase()) {
        throw new Error(`the payer key ${payer} paid for another vault (${String(r.vault)}); use that vault's server`);
      }
      return { nonce: r.nonce, validBefore: BigInt(r.validBefore) };
    },
    /**
     * Holds the key for one payment or refund; returns the release. A file left by a server that stopped during an
     * operation keeps the key held, which is safe, until it is removed by hand.
     */
    hold(payer: Address): () => void {
      const path = busyFile(payer);
      try {
        closeSync(openSync(path, "wx", 0o600));
      } catch (err) {
        if ((err as NodeJS.ErrnoException).code !== "EEXIST") throw err;
        throw new Error(`the payer key ${payer} is in use by another payment or refund; if none runs, a server stopped during one: remove ${getAddress(payer)}.busy`);
      }
      return () => {
        try {
          unlinkSync(path);
        } catch {
          // Already gone.
        }
      };
    },
    busy(payer: Address): boolean {
      return statSync(busyFile(payer), { throwIfNoEntry: false }) !== undefined;
    },
    list(): Address[] {
      return readdirSync(dir)
        .filter((n) => /^0x[0-9a-fA-F]{40}\.key$/.test(n))
        .map((n) => getAddress(n.slice(0, 42)));
    },
  };
}

export type PayerKeyStore = ReturnType<typeof payerKeyStore>;

/** Writes a file durably: a temporary file synced to disk, then linked (never over an existing file) or renamed. */
function write(dir: string, path: string, data: string, exclusive: boolean) {
  const tmp = `${path}.${process.pid}.${Date.now()}.tmp`;
  const fd = openSync(tmp, "wx", 0o600);
  try {
    writeSync(fd, data);
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
  try {
    if (exclusive) linkSync(tmp, path);
    else renameSync(tmp, path);
  } finally {
    if (exclusive) unlinkSync(tmp);
  }
  const d = openSync(dir, "r");
  try {
    fsyncSync(d);
  } finally {
    closeSync(d);
  }
}
